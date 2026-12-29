"""Retry only GitHub-hosted runner allocation failures on the current main push."""

import json
import os
from pathlib import Path
import subprocess


IOS = "iOS unsigned build (Xcode 27)"
REQUIRED = {
    "Prepare pipeline",
    "Flutter analyze, test and Android debug build",
    "Backend test, PostgreSQL regression and vet",
}
UNASSIGNED = "The job was not acquired by Runner of type hosted even after multiple attempts"


def github(path, method="GET"):
    endpoint = f"repos/{os.environ['GITHUB_REPOSITORY']}/{path}"
    output = subprocess.check_output(["gh", "api", "--method", method, endpoint])
    return json.loads(output) if output.strip() else None


def retry(run, api=github):
    attempt = run["run_attempt"]
    if not (run["event"] == "push" and run["head_branch"] == "main"
            and run["path"] == ".github/workflows/pipeline.yml"
            and run["conclusion"] == "failure" and attempt in (1, 2)):
        return "Outside the main pipeline retry policy."

    path = f"actions/runs/{run['id']}"
    result = api(f"{path}/attempts/{attempt}/jobs?per_page=100")
    jobs = result["jobs"]
    ios = [job for job in jobs if job["name"] == IOS]
    passed = {job["name"] for job in jobs if job["conclusion"] == "success"}
    if (len(jobs) != result["total_count"] or len(ios) != 1 or passed != REQUIRED
            or any(job["conclusion"] not in ("success", "skipped")
                   for job in jobs if job["name"] != IOS)):
        return "The iOS job is not the only blocked verification."

    job = ios[0]
    if (job["conclusion"] != "cancelled" or job["labels"] != ["xcode-27"]
            or job["runner_id"] or job["runner_name"] or job["steps"]):
        return "The job ran or was not cancelled before runner assignment."

    check_id = int(job["check_run_url"].rsplit("/", 1)[1])
    annotations = api(f"check-runs/{check_id}/annotations")
    failures = [a["message"] for a in annotations if a["annotation_level"] == "failure"]
    if failures != [UNASSIGNED]:
        return "No matching hosted runner allocation error."

    # A manual rerun or newer push may have arrived since workflow_run fired.
    latest = api(path)
    if (latest["status"] != "completed" or latest["conclusion"] != "failure"
            or latest["run_attempt"] != attempt or latest["head_sha"] != run["head_sha"]
            or api("git/ref/heads/main")["object"]["sha"] != run["head_sha"]):
        return "A newer commit or attempt superseded this failure."

    api(f"actions/jobs/{job['id']}/rerun", method="POST")
    return f"Requested iOS attempt {attempt + 1}/3 for {run['html_url']}."


if __name__ == "__main__":
    event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())
    print(retry(event["workflow_run"]))
