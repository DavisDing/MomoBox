#!/usr/bin/env python3
"""Measure a release APK or an isolated MomoBox Compose deployment."""

import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
import http.client
import json
import math
import os
from pathlib import Path
import re
import secrets
from statistics import median
import subprocess
from time import monotonic, sleep
from uuid import uuid4


REPO = Path(__file__).resolve().parents[2]
PACKAGE = "com.example.momo_box"
MAIN_ACTIVITY = f"{PACKAGE}/.MainActivity"
PULL = "/api/v1/sync/pull?cursor=0&limit=100"
HTTP_ERRORS = (OSError, http.client.HTTPException, ValueError)


def run(*command, env=None, timeout=60):
    result = subprocess.run(
        command, env=env, timeout=timeout, text=True, capture_output=True
    )
    if result.returncode:
        raise RuntimeError(
            f"{subprocess.list2cmdline(command)} exited with {result.returncode}\n"
            f"{result.stdout}{result.stderr}"
        )
    return result.stdout.strip()


def distribution(samples, percentiles):
    values = sorted(samples)
    return {
        "samples": len(values),
        "p50": round(median(values), 3),
        **{
            f"p{rank}": round(values[math.ceil(rank / 100 * len(values)) - 1], 3)
            for rank in percentiles
        },
    }


def launch_android():
    output = run(
        "adb", "shell", "am", "start", "-S", "-W", "-n", MAIN_ACTIVITY,
        "-a", "android.intent.action.MAIN", "-c", "android.intent.category.LAUNCHER",
    )
    timing = re.search(r"^TotalTime:\s*(\d+)\s*$", output, re.MULTILINE)
    activity = re.search(r"^Activity: (\S+)$", output, re.MULTILINE)
    if (
        not re.search(r"^Status: ok$", output, re.MULTILINE)
        or not re.search(r"^LaunchState: COLD$", output, re.MULTILINE)
        or not activity
        or activity[1] not in (MAIN_ACTIVITY, f"{PACKAGE}/{PACKAGE}.MainActivity")
        or not timing
        or int(timing[1]) == 0
    ):
        raise RuntimeError(f"No valid cold launch measurement:\n{output}")
    sleep(2)
    memory = run("adb", "shell", "dumpsys", "meminfo", PACKAGE)
    pss = re.search(r"\bTOTAL PSS:\s*(\d+)", memory)
    if not pss or int(pss[1]) == 0:
        raise RuntimeError(f"No app process memory measurement:\n{memory}")
    return {"ttid_ms": int(timing[1]), "pss_kib_at_2s": int(pss[1])}


def measure_android(apk, report):
    report.update(
        apk_source=os.environ.get("APK_SOURCE", "local"),
        apk_bytes=apk.stat().st_size,
        scenario="Fresh install and subsequent process-cold starts with notifications granted and no NAS setup",
        device=run("adb", "shell", "getprop", "ro.build.fingerprint"),
        cold_launches=[],
    )
    installed = run("adb", "shell", "pm", "list", "packages", PACKAGE)
    if f"package:{PACKAGE}" in installed.splitlines():
        raise RuntimeError("The cold-install measurement needs a fresh emulator")
    run("adb", "install", str(apk), timeout=120)
    # Keep Android's permission activity out of the startup samples.
    run("adb", "shell", "pm", "grant", PACKAGE, "android.permission.POST_NOTIFICATIONS")
    report["first_launch"] = launch_android()
    samples = report["cold_launches"]
    for _ in range(10):
        samples.append(launch_android())
    report["subsequent_ttid_ms"] = distribution([s["ttid_ms"] for s in samples], [95])
    report["subsequent_pss_kib"] = distribution([s["pss_kib_at_2s"] for s in samples], [95])


def api(connection, path, *, method="GET", payload=None, token=None, status=200):
    headers = {"Authorization": f"Bearer {token}"} if token else {}
    body = None
    if payload is not None:
        body = json.dumps(payload)
        headers["Content-Type"] = "application/json"
    connection.request(method, path, body, headers)
    response = connection.getresponse()
    data = response.read()
    if response.status != status:
        raise ValueError(f"{method} {path}: HTTP {response.status}")
    if status == 204 and not data:
        return {}
    result = json.loads(data)
    if not isinstance(result, dict):
        raise ValueError(f"{method} {path}: expected a JSON object")
    return result


def wait_for_backend(port, started):
    last_error = ""
    with closing(http.client.HTTPConnection("127.0.0.1", port, timeout=2)) as conn:
        while monotonic() - started < 60:
            try:
                if api(conn, "/api/v1/health").get("status") == "ok":
                    return round((monotonic() - started) * 1000, 3)
                last_error = "Health response was not ok"
            except HTTP_ERRORS as error:
                last_error = str(error)
                conn.close()
            sleep(0.05)
    raise RuntimeError(f"Backend did not become healthy: {last_error}")


def sync_token(port, *, check_sessions=False):
    account = {"email": "perf@example.test", "password": secrets.token_hex(16)}
    with closing(http.client.HTTPConnection("127.0.0.1", port, timeout=5)) as conn:
        registration = api(
            conn, "/api/v1/auth/register", method="POST", status=201,
            payload={**account, "nickname": "Performance fixture"},
        )
        api(conn, "/api/v1/families/initialize", method="POST", token=registration["access_token"])
        # The mobile client logs in without a device, registers it, then binds
        # the session through refresh. Test that path as well as device login.
        session = api(conn, "/api/v1/auth/login", method="POST", payload=account)
        if check_sessions:
            api(conn, "/api/v1/home-assistant/integrations", token=session["access_token"], status=403)
        device = {"device_id": str(uuid4()), "device_name": "CI app", "platform": "other"}
        api(conn, "/api/v1/devices", method="POST", status=201,
            token=session["access_token"], payload=device)
        bound = api(conn, "/api/v1/auth/refresh", method="POST", payload={
            "refresh_token": session["refresh_token"], "device_id": device["device_id"],
        })
        token = bound["access_token"]
        if check_sessions:
            api(conn, "/api/v1/me", token=session["access_token"], status=401)
            api(conn, "/api/v1/home-assistant/integrations", token=token)
        snapshot = api(conn, "/api/v1/sync/bootstrap", token=token)
        confirmation = api(
            conn, "/api/v1/sync/bootstrap/confirm", method="POST", token=token,
            payload={"mode": "join_and_merge", "snapshot_cursor": snapshot["server_cursor"],
                     "checkpoint": snapshot["checkpoint"]},
        )
        if confirmation.get("accepted") is not True:
            raise ValueError("The backend did not accept bootstrap confirmation")
        pull_once(conn, token)
        login_device = {**device, "device_id": str(uuid4())}
        login = api(
            conn, "/api/v1/auth/login", method="POST", payload={
                **account, "device": login_device,
            },
        )
        pull_once(conn, login["access_token"])
        if check_sessions:
            rotated = api(conn, "/api/v1/auth/refresh", method="POST",
                          payload={"refresh_token": bound["refresh_token"]})
            api(conn, "/api/v1/auth/logout", method="POST", token=token, status=204,
                payload={"refresh_token": bound["refresh_token"]})
            api(conn, "/api/v1/me", token=token, status=401)
            api(conn, "/api/v1/me", token=rotated["access_token"], status=401)
            api(conn, "/api/v1/auth/refresh", method="POST", status=401,
                payload={"refresh_token": rotated["refresh_token"]})
            api(conn, "/api/v1/me", token=login["access_token"])
            api(conn, "/api/v1/auth/logout-all", method="POST", token=login["access_token"],
                payload={"confirm": True}, status=204)
            api(conn, "/api/v1/me", token=login["access_token"], status=401)
            api(conn, "/api/v1/auth/refresh", method="POST", status=401,
                payload={"refresh_token": registration["refresh_token"]})
        login = api(conn, "/api/v1/auth/login", method="POST",
                    payload={**account, "device": login_device})
    return login["access_token"]


def pull_once(connection, token):
    if api(connection, PULL, token=token) != {"changes": [], "next_cursor": 0, "has_more": False}:
        raise ValueError("Sync pull did not return the expected empty family page")


def sync_load(port, token, docker, container_id, report):
    concurrency = 4
    duration = 12
    with closing(http.client.HTTPConnection("127.0.0.1", port, timeout=3)) as conn:
        for _ in range(5):
            pull_once(conn, token)

    started = monotonic()
    deadline = started + duration

    def worker():
        samples, errors = [], Counter()
        with closing(http.client.HTTPConnection("127.0.0.1", port, timeout=3)) as conn:
            while monotonic() < deadline:
                request_start = monotonic()
                try:
                    pull_once(conn, token)
                except HTTP_ERRORS as error:
                    errors[str(error)] += 1
                    conn.close()
                    sleep(0.05)
                else:
                    samples.append((monotonic() - request_start) * 1000)
        return samples, errors, monotonic()

    stats = report["backend_load_samples"] = []
    with ThreadPoolExecutor(max_workers=concurrency) as pool:
        workers = [pool.submit(worker) for _ in range(concurrency)]
        for _ in range(3):
            sleep(2)
            sample_started = monotonic()
            if sample_started >= deadline:
                break
            usage = docker("stats", "--no-stream", "--format", "{{.CPUPerc}}|{{.MemUsage}}", container_id, timeout=15)
            cpu, memory = usage.split("|", 1)
            stats.append({
                "during_load": monotonic() <= deadline,
                "sample_started_s": round(sample_started - started, 3),
                "cpu_percent": float(cpu.removesuffix("%")),
                "memory_usage": memory.split(" / ", 1)[0],
            })
        samples, errors, finished = [], Counter(), started
        for worker_result in workers:
            timings, failures, worker_finished = worker_result.result()
            samples.extend(timings)
            errors.update(failures)
            finished = max(finished, worker_finished)
        elapsed = finished - started

    requests = len(samples) + sum(errors.values())
    report["sync_pull"] = {
        "endpoint": PULL,
        "fixture": "authenticated device in an empty family",
        "workers": concurrency,
        "duration_s": round(elapsed, 3),
        "requests": requests,
        "successful_requests_per_second": round(len(samples) / elapsed, 3),
        "error_rate": round(sum(errors.values()) / requests, 6) if requests else None,
        "errors": dict(errors),
        "successful_latency_ms": distribution(samples, [95, 99]) if samples else None,
    }
    if errors or not samples or not any(sample["during_load"] for sample in stats):
        raise RuntimeError("Sync workload failed or did not produce valid load samples")


def measure_docker(report, *, smoke_only=False):
    password = secrets.token_hex(16)
    image = "momobox-backend:performance"
    # Use only test values for all Compose interpolation, including optional integrations.
    env = {key: os.environ[key] for key in ("HOME", "PATH") if key in os.environ}
    env.update(
        MOMO_BACKEND_IMAGE=image,
        APP_VERSION="dev",
        MOMO_BACKEND_PORT="127.0.0.1:18473",
        POSTGRES_DB="momo",
        POSTGRES_USER="momo",
        POSTGRES_PASSWORD=password,
        DATABASE_URL=f"postgres://momo:{password}@postgres:5432/momo?sslmode=disable",
        JWT_SECRET=secrets.token_hex(32),
        REFRESH_TOKEN_PEPPER=secrets.token_hex(32),
        HA_TOKEN_ENCRYPTION_KEY=secrets.token_hex(16),
    )
    project = f"momobox-perf-{secrets.token_hex(5)}"

    def docker(*args, timeout=60):
        return run("docker", *args, env=env, timeout=timeout)

    def compose(*args, timeout=60):
        return docker(
            "compose", "--project-name", project, "--env-file", "/dev/null",
            "--file", str(REPO / "deploy/nas/docker-compose.yaml"), *args, timeout=timeout,
        )

    report["image_bytes"] = int(docker("image", "inspect", "--format", "{{.Size}}", image))
    report["image_id"] = docker("image", "inspect", "--format", "{{.Id}}", image)
    report["docker_version"] = docker("version", "--format", "{{.Server.Version}}")
    report["restart_ready_ms"] = []
    try:
        compose("up", "--detach", "--wait", "--wait-timeout", "90", "postgres", timeout=240)
        compose("create", "momo-backend")
        container = compose("ps", "--all", "--quiet", "momo-backend")

        def start_backend():
            started = monotonic()
            docker("start", container)
            address = docker("port", container, "18473/tcp")
            port = int(address.removeprefix("127.0.0.1:"))
            return port, wait_for_backend(port, started)

        port, report["fresh_ready_ms"] = start_backend()
        if smoke_only:
            token = sync_token(port, check_sessions=True)
            with closing(http.client.HTTPConnection("127.0.0.1", port, timeout=5)) as conn:
                pull_once(conn, token)
            return
        for _ in range(3):
            docker("stop", "--timeout", "15", container)
            port, elapsed_ms = start_backend()
            report["restart_ready_ms"].append(elapsed_ms)
        sync_load(port, sync_token(port), docker, container, report)
    except Exception:
        print(compose("logs", "--no-color", "--tail", "75"), flush=True)
        raise
    finally:
        compose("down", "--volumes", timeout=120)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="target", required=True)
    android = subparsers.add_parser("android")
    android.add_argument("report", type=Path)
    android.add_argument("apk", type=Path)
    subparsers.add_parser("docker").add_argument("report", type=Path)
    subparsers.add_parser("docker-smoke").add_argument("report", type=Path)
    args = parser.parse_args()

    report = {
        "commit": os.environ.get("GITHUB_SHA"),
        "runner_image": os.environ.get("ImageVersion"),
        "target": args.target,
        "status": "failed",
    }
    try:
        if args.target == "android":
            measure_android(args.apk, report)
        else:
            measure_docker(report, smoke_only=args.target == "docker-smoke")
        report["status"] = "completed"
    except Exception as error:
        report["error"] = str(error)
        raise
    finally:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        result = json.dumps(report, indent=2) + "\n"
        args.report.write_text(result, encoding="utf-8")
        print(result, end="", flush=True)


if __name__ == "__main__":
    main()
