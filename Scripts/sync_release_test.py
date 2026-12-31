"""用 GitHub 的公开验收和发布记录检查同步入口，不发送调度请求。"""
import unittest

import sync_release


class SyncReleaseTest(unittest.TestCase):
    def setUp(self):
        self.release = dict(id=41, tag_name="v1.2.3", draft=False, prerelease=False,
                            published_at="2026-03-01T00:00:00Z",
                            assets=[dict(updated_at="2026-02-28T23:59:00Z") for _ in range(7)])
        self.run = dict(id=51, workflow_id=468252300, event="release", head_branch="v1.2.3",
                        status="completed", conclusion="success", head_sha="abc", run_attempt=1,
                        repository=dict(id=1507359874), head_repository=dict(id=1507359874),
                        created_at="2026-03-01T00:00:01Z", run_started_at="2026-03-01T00:00:02Z")
        self.check = dict(name="check", conclusion="success",
                          steps=[dict(name='Run python3 Scripts/check_release.py "$TAG"', conclusion="success")])
        self.runs = [self.run]
        self.responses = {
            "releases/latest": self.release,
            "actions/workflows/468252300/runs?event=release&branch=v1.2.3&per_page=1": dict(workflow_runs=self.runs),
            "actions/runs/51/attempts/1/jobs": dict(jobs=[self.check]),
            "git/ref/tags/v1.2.3": dict(object=dict(type="commit", sha="abc")),
            "compare/abc...def": dict(status="ahead"),
        }

    def verify(self, run_id="51"):
        return sync_release.verified_release(run_id, "def", self.responses.__getitem__)

    def test_published_and_checked(self):
        self.assertEqual(self.verify(), 41)
        self.responses["compare/abc...def"]["status"] = "identical"
        self.assertEqual(self.verify(), 41)

    def test_no_stable_release(self):
        for changes in (dict(draft=True), dict(prerelease=True), dict(tag_name="rehearsal"),
                        dict(tag_name="v1.2.3-rc1"), dict(published_at=None)):
            with self.subTest(changes=changes):
                self.responses["releases/latest"] = self.release | changes
                self.assertIsNone(self.verify())
        self.responses["releases/latest"] = None
        self.assertIsNone(self.verify())

    def test_old_run_or_missing_check(self):
        self.assertIsNone(self.verify("50"))
        self.assertIsNone(self.verify("51/../52"))
        self.assertIsNone(self.verify(""))
        self.runs.clear()
        self.assertIsNone(self.verify())

    def test_wrong_source_or_result(self):
        for changes in (dict(event="pull_request"), dict(workflow_id=42), dict(head_branch="v1.2.2"),
                        dict(head_repository=dict(id=42)), dict(repository=dict(id=42)),
                        dict(status="in_progress"), dict(conclusion="failure"), dict(conclusion="cancelled"),
                        dict(created_at="2026-02-28T23:59:59Z"), dict(head_sha="moved")):
            with self.subTest(changes=changes):
                self.runs[0] = self.run | changes
                self.assertIsNone(self.verify())

    def test_job_or_step_skipped(self):
        for jobs in ([], [self.check | dict(conclusion="skipped")],
                     [self.check | dict(steps=[dict(name="Set up job", conclusion="success")])],
                     [self.check | dict(steps=[self.check["steps"][0] | dict(conclusion="skipped")])]):
            with self.subTest(jobs=jobs):
                self.responses["actions/runs/51/attempts/1/jobs"]["jobs"] = jobs
                self.assertIsNone(self.verify())

    def test_unmerged_tag(self):
        self.responses["compare/abc...def"]["status"] = "diverged"
        self.assertIsNone(self.verify())

    def test_replaced_or_removed_asset(self):
        self.release["assets"][0]["updated_at"] = "2026-03-02T00:00:00Z"
        self.assertIsNone(self.verify())
        self.release["assets"].pop(0)
        self.assertIsNone(self.verify())


if __name__ == "__main__":
    unittest.main()
