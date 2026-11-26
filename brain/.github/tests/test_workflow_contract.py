#!/usr/bin/env python3
"""Policy tests for Brain's workflows in the repository root (stdlib only).

Brain lives in brain/ of the symaira-desktop repository, but GitHub reads
workflows only from the git top level: `.github/workflows/brain-*.yml`. GitHub
matches required checks by check name across all workflows, and a required
check from a path-filtered workflow never reports on unrelated pull requests, so:

* every Brain workflow and job is named with a `Brain ` prefix (unique names);
* `brain-ci.yml` (it holds the required checks) has no `on.paths` filter, and
  every job except `changes` hangs off the always-running `changes` job, so a
  Desktop-only pull request skips them instead of leaving them absent;
* Brain jobs stay on GitHub-hosted runners (never through macos-runner.yml).
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

TOP = Path(__file__).resolve().parents[3]
WORKFLOWS = TOP / ".github" / "workflows"
BRAIN = sorted(WORKFLOWS.glob("brain-*.yml"))


def top_level_block(text: str, key: str) -> str:
    match = re.search(rf"(?m)^{re.escape(key)}:[^\n]*\n((?:[ \t]+[^\n]*\n|\n)*)", text)
    return match.group(0) if match else ""


def jobs(text: str) -> dict[str, str]:
    """Job id -> raw text of the job block (two-space indented keys under `jobs:`)."""
    block = top_level_block(text, "jobs")
    parts = re.split(r"(?m)^  ([A-Za-z0-9_-]+):[ \t]*\n", block)
    # parts = [header, id1, body1, id2, body2, ...]
    return {parts[i]: parts[i + 1] for i in range(1, len(parts) - 1, 2)}


def job_name(body: str) -> str | None:
    match = re.search(r"(?m)^    name:[ \t]*(.+?)[ \t]*$", body)
    return match.group(1).strip("'\"") if match else None


@unittest.skipUnless(WORKFLOWS.is_dir() and BRAIN, "needs the Brain workflows in the git top level")
class BrainWorkflowContract(unittest.TestCase):
    def test_workflow_names_are_prefixed_and_unique(self) -> None:
        names = {}
        for path in BRAIN:
            match = re.search(r"(?m)^name:[ \t]*(.+?)[ \t]*$", path.read_text())
            assert match is not None, path.name
            name = match.group(1).strip("'\"")
            self.assertTrue(name.startswith("Brain "), f"{path.name}: workflow name {name!r}")
            names.setdefault(name, []).append(path.name)
        self.assertEqual([n for n, files in names.items() if len(files) > 1], [])
        for other in WORKFLOWS.glob("*.yml"):
            if other in BRAIN:
                continue
            match = re.search(r"(?m)^name:[ \t]*(.+?)[ \t]*$", other.read_text())
            if match:
                self.assertNotIn(match.group(1).strip("'\""), names, f"{other.name} reuses a Brain workflow name")

    def test_every_job_has_a_unique_brain_prefixed_name(self) -> None:
        seen: dict[str, str] = {}
        for path in BRAIN:
            for job_id, body in jobs(path.read_text()).items():
                name = job_name(body)
                assert name is not None, f"{path.name}:{job_id} needs an explicit Brain-prefixed name"
                self.assertTrue(name.startswith("Brain "), f"{path.name}:{job_id}: {name!r}")
                self.assertNotIn(name, seen, f"{path.name}:{job_id} duplicates {seen.get(name)}")
                seen[name] = f"{path.name}:{job_id}"

    def test_required_check_workflow_has_no_path_filter(self) -> None:
        text = (WORKFLOWS / "brain-ci.yml").read_text()
        on = top_level_block(text, "on")
        self.assertIn("pull_request:", on)
        for forbidden in ("paths:", "paths-ignore:"):
            self.assertNotIn(forbidden, on, "a required check must start on every pull request")

    def test_brain_ci_jobs_hang_off_the_changes_job(self) -> None:
        ci_jobs = jobs((WORKFLOWS / "brain-ci.yml").read_text())
        self.assertIn("changes", ci_jobs)
        self.assertNotIn("needs:", ci_jobs["changes"])
        for job_id, body in ci_jobs.items():
            if job_id == "changes":
                continue
            if job_id == "publish-coverage-data":  # push-to-main only, needs coverage
                continue
            self.assertRegex(body, r"(?m)^    needs:[ \t]*(changes|\[[^\]]*changes[^\]]*\])", job_id)
            self.assertRegex(body, r"needs\.changes\.outputs\.(brain|native|gui) != 'false'", job_id)

    def test_required_jobs_exist_under_their_proposed_names(self) -> None:
        names = {job_name(body) for body in jobs((WORKFLOWS / "brain-ci.yml").read_text()).values()}
        for required in ("Brain build-test", "Brain stdio-hygiene", "Brain rust-audit", "Brain Core (Desktop)"):
            self.assertIn(required, names)

    def test_brain_jobs_stay_on_hosted_runners(self) -> None:
        for path in BRAIN:
            text = path.read_text()
            self.assertNotIn("macos-runner.yml", text, path.name)
            self.assertNotIn("self-hosted", text, path.name)

    def test_concurrency_groups_do_not_collide_with_desktop(self) -> None:
        for path in BRAIN:
            text = path.read_text()
            group = re.search(r"(?m)^  group:[ \t]*(.+)$", top_level_block(text, "concurrency"))
            if group is None:
                continue
            value = group.group(1)
            # `${{ github.workflow }}-...` is unique through the Brain workflow name.
            self.assertTrue("github.workflow" in value or value.startswith("brain-"), f"{path.name}: {value}")

    def test_paths_are_brain_prefixed(self) -> None:
        for path in BRAIN:
            text = path.read_text()
            self.assertNotRegex(text, r"(?m)^\s*-\s*'browse/\*\*'", path.name)
            self.assertNotRegex(text, r"(?m)^\s*working-directory:[ \t]*(browse|scope|operate|history)[ \t]*$", path.name)


if __name__ == "__main__":
    unittest.main()
