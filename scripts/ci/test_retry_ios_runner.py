"""Exercise the retry policy in Actions without making any GitHub requests."""

import unittest

from retry_ios_runner import retry


class RetryTest(unittest.TestCase):
    def setUp(self):
        self.run_info = dict(id=42, event="push", path=".github/workflows/pipeline.yml",
                             head_branch="main", head_sha="abc", conclusion="failure",
                             run_attempt=2, status="completed", html_url="run/42")
        self.ios = dict(id=17, name="iOS unsigned build (Xcode 27)", conclusion="cancelled",
                        labels=["xcode-27"], runner_id=0, runner_name="", steps=[],
                        check_run_url="https://api.github.com/repos/example/app/check-runs/99")
        self.jobs = [
            self.ios,
            dict(name="Prepare pipeline", conclusion="success"),
            dict(name="Flutter analyze, test and Android debug build", conclusion="success"),
            dict(name="Backend test, PostgreSQL regression and vet", conclusion="success"),
            dict(name="Build release packages", conclusion="skipped"),
        ]
        self.responses = {
            "actions/runs/42/attempts/2/jobs?per_page=100": dict(total_count=5, jobs=self.jobs),
            "check-runs/99/annotations": [dict(
                annotation_level="failure",
                message="The job was not acquired by Runner of type hosted even after multiple attempts",
            )],
            "actions/runs/42": self.run_info.copy(),
            "git/ref/heads/main": dict(object=dict(sha="abc")),
        }
        self.writes = []

    def api(self, path, method="GET"):
        if method == "GET":
            return self.responses[path]
        self.writes.append((method, path))

    def test_retry_only_the_unassigned_job(self):
        for attempt in (1, 2):
            with self.subTest(attempt=attempt):
                self.writes.clear()
                self.run_info["run_attempt"] = attempt
                self.responses["actions/runs/42"]["run_attempt"] = attempt
                self.responses[f"actions/runs/42/attempts/{attempt}/jobs?per_page=100"] = (
                    self.responses["actions/runs/42/attempts/2/jobs?per_page=100"]
                )
                retry(self.run_info, self.api)
                self.assertEqual(self.writes, [("POST", "actions/jobs/17/rerun")])

    def test_excluded_runs(self):
        for change in [dict(event="pull_request"), dict(head_branch="feature"),
                       dict(path="other.yml"), dict(conclusion="cancelled"), dict(run_attempt=3)]:
            with self.subTest(change=change):
                retry({**self.run_info, **change}, self.api)
                self.assertEqual(self.writes, [])

    def test_never_retry_after_start_or_on_build_failure(self):
        for change in [dict(conclusion="failure"), dict(steps=[{"name": "Build"}]),
                       dict(runner_id=12), dict(runner_name="Mac"), dict(labels=["ubuntu-latest"])]:
            with self.subTest(change=change):
                self.jobs[0] = {**self.ios, **change}
                retry(self.run_info, self.api)
                self.assertEqual(self.writes, [])

    def test_flutter_failure_blocks_retry(self):
        self.jobs[2]["conclusion"] = "failure"
        retry(self.run_info, self.api)
        self.assertEqual(self.writes, [])

    def test_no_retry_if_packaging_already_ran(self):
        self.jobs[-1]["conclusion"] = "success"
        retry(self.run_info, self.api)
        self.assertEqual(self.writes, [])

    def test_manual_cancellation_or_missing_annotation(self):
        for annotations in [[], [dict(annotation_level="failure", message="Cancelled by user")]]:
            self.responses["check-runs/99/annotations"] = annotations
            retry(self.run_info, self.api)
            self.assertEqual(self.writes, [])

    def test_new_push_or_manual_rerun(self):
        self.responses["git/ref/heads/main"]["object"]["sha"] = "new"
        retry(self.run_info, self.api)
        self.responses["git/ref/heads/main"]["object"]["sha"] = "abc"
        self.responses["actions/runs/42"]["run_attempt"] = 3
        retry(self.run_info, self.api)
        self.assertEqual(self.writes, [])


if __name__ == "__main__":
    unittest.main()
