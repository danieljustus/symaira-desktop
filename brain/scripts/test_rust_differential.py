import contextlib
import importlib.util
import io
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

SCRIPTS = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPTS))
SPEC = importlib.util.spec_from_file_location("rust_differential", SCRIPTS / "rust-differential.py")
assert SPEC is not None and SPEC.loader is not None
DIFFERENTIAL = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = DIFFERENTIAL
SPEC.loader.exec_module(DIFFERENTIAL)
import differential_process as DIFFERENTIAL_PROCESS  # noqa: E402


class SealedPinMappingTests(unittest.TestCase):
    """#997: sealed transcripts keep the old managed pins; replay maps them to the shipped ones."""

    def setUp(self):
        self.sealed = DIFFERENTIAL._load_cores(DIFFERENTIAL._SEALED_MANIFEST)
        self.shipped = DIFFERENTIAL._load_cores(DIFFERENTIAL._SHIPPED_MANIFEST)
        self.rules = DIFFERENTIAL.sealed_pin_substitutions()

    def map(self, text):
        return DIFFERENTIAL.map_sealed_pins(text.encode(), self.rules).decode()

    def test_maps_version_asset_and_digest_of_changed_cores(self):
        for name in ("symvault", "symcockpit"):
            old, new = self.sealed[name], self.shipped[name]
            if old["version"] == new["version"]:
                continue
            self.assertEqual(self.map(f'"version":"{old["version"]}"'), f'"version":"{new["version"]}"')
            for (old_asset, old_sha), (new_asset, new_sha) in zip(
                sorted(old["sha256"].items()), sorted(new["sha256"].items())
            ):
                self.assertEqual(self.map(old_asset), new_asset)
                self.assertEqual(self.map(old_sha), new_sha)

    def test_leaves_unrelated_numbers_and_unchanged_pins_alone(self):
        for text in ("10.6.2", "0.6.2.1", "x0.22.1", "version 1.0.0"):
            with self.subTest(text=text):
                self.assertEqual(self.map(text), text)

    def test_stub_executable_hash_follows_the_version(self):
        old, new = self.sealed["symcockpit"]["version"], self.shipped["symcockpit"]["version"]
        digest = DIFFERENTIAL.hashlib.sha256
        self.assertEqual(
            self.map(digest(DIFFERENTIAL._stub_executable(old)).hexdigest()),
            digest(DIFFERENTIAL._stub_executable(new)).hexdigest(),
        )


@unittest.skipUnless(os.name == "posix", "process groups and PTYs are POSIX-only")
class CliAdditionsTests(unittest.TestCase):
    """Declared CLI additions are applied to the sealed top-level usage and to nothing else."""

    FIXTURES = ("darwin", "linux")

    def sealed_cases(self, os_name):
        path = DIFFERENTIAL._REPO_ROOT / f"rust/symbrain-cli/tests/fixtures/rust_differential_go.{os_name}.json"
        return json.loads(path.read_text(encoding="utf-8"))["cases"]

    def test_exactly_the_usage_cases_are_rewritten_in_every_sealed_transcript(self):
        for os_name in self.FIXTURES:
            rewritten = set()
            for name, entry in self.sealed_cases(os_name).items():
                for stream in ("stdout", "stderr"):
                    data = DIFFERENTIAL._unb64(entry[stream])
                    if DIFFERENTIAL.with_cli_additions(data) != data:
                        rewritten.add(name)
            self.assertEqual(rewritten, DIFFERENTIAL.USAGE_CASES, os_name)

    def test_rewrite_inserts_only_the_declared_lines_after_the_guard_line(self):
        sealed = DIFFERENTIAL._unb64(self.sealed_cases("linux")["help"]["stdout"])
        added = DIFFERENTIAL.with_cli_additions(sealed)
        declared = json.loads(DIFFERENTIAL._CLI_ADDITIONS.read_text(encoding="utf-8"))["additions"]
        lines = [line for line in added.decode().splitlines(keepends=True) if line not in sealed.decode()]
        self.assertEqual([line.split()[0] for line in lines], [entry["name"] for entry in declared])
        self.assertEqual(added.replace("".join(lines).encode(), b"", 1), sealed)
        anchor_at = added.index(DIFFERENTIAL._USAGE_ANCHOR) + len(DIFFERENTIAL._USAGE_ANCHOR)
        self.assertTrue(added[anchor_at:].startswith(lines[0].encode()))

    def test_other_text_is_untouched_and_a_missing_anchor_is_an_error(self):
        self.assertEqual(DIFFERENTIAL.with_cli_additions(b"anything else\n"), b"anything else\n")
        with self.assertRaises(RuntimeError):
            DIFFERENTIAL.with_cli_additions(DIFFERENTIAL._USAGE_HEADER + b"\n")


class RetiredCoresTests(unittest.TestCase):
    """R4: sealed doctor/setup transcripts lose exactly the retired cores' entries."""

    ROOT = DIFFERENTIAL._REPO_ROOT / "rust/symbrain-cli/tests/fixtures"

    def sealed_cases(self, os_name):
        path = self.ROOT / f"rust_differential_go.{os_name}.json"
        return json.loads(path.read_text(encoding="utf-8"))["cases"]

    def test_retired_cores_are_the_declared_table_and_not_in_the_shipped_manifest(self):
        self.assertEqual(DIFFERENTIAL.retired_binaries(), ["symdesk", "symbrowse"])
        shipped = DIFFERENTIAL._load_cores(DIFFERENTIAL._SHIPPED_MANIFEST)
        self.assertEqual(sorted(shipped), ["symcockpit", "symvault"])

    def test_exactly_the_declared_cases_are_rewritten_in_every_sealed_transcript(self):
        for os_name in ("darwin", "linux"):
            rewritten = set()
            for name, entry in self.sealed_cases(os_name).items():
                changed = any(
                    DIFFERENTIAL.with_retired_cores(DIFFERENTIAL._unb64(entry[stream])) != DIFFERENTIAL._unb64(entry[stream])
                    for stream in ("stdout", "stderr")
                )
                files = DIFFERENTIAL._manifest_from_json(entry["manifest"]) if entry.get("manifest") else {}
                changed = changed or DIFFERENTIAL.without_retired_files(files) != files
                if changed:
                    rewritten.add(name)
            self.assertEqual(rewritten, DIFFERENTIAL.RETIRED_CORE_CASES, os_name)

    def test_no_retired_core_survives_in_the_rewritten_text(self):
        for os_name in ("darwin", "linux"):
            for name, entry in self.sealed_cases(os_name).items():
                for stream in ("stdout", "stderr"):
                    text = DIFFERENTIAL.with_retired_cores(DIFFERENTIAL._unb64(entry[stream]))
                    for binary in (b"symdesk", b"symbrowse"):
                        self.assertNotIn(binary, text, f"{os_name}/{name}/{stream}")

    def test_json_elements_keep_valid_commas_and_human_summary_follows(self):
        text = b'{"managed_cores":[{"name":"symbrowse","pinned":"v1"},{"name":"symcockpit","pinned":"2"},{"name":"symdesk","pinned":"v3"},{"name":"symvault","pinned":"v4"}]}'
        self.assertEqual(
            json.loads(DIFFERENTIAL.with_retired_cores(text))["managed_cores"],
            [{"name": "symcockpit", "pinned": "2"}, {"name": "symvault", "pinned": "v4"}],
        )
        human = "  ✓  symcockpit 1 (already installed)\n  ✓  symdesk 2 (already installed)\n\n0 fixed, 2 already correct\n".encode()
        self.assertEqual(
            DIFFERENTIAL.with_retired_cores(human),
            "  ✓  symcockpit 1 (already installed)\n\n0 fixed, 1 already correct\n".encode(),
        )

    def test_other_text_is_untouched(self):
        self.assertEqual(DIFFERENTIAL.with_retired_cores(b"symvault symcockpit\n"), b"symvault symcockpit\n")


class ChildDeadlineTests(unittest.TestCase):
    """#946: PTY and pipe children get a real deadline and die with their whole process group."""

    # The leader backgrounds a SIGTERM-ignoring grandchild that inherits stdio,
    # records its pid, then (hang mode) blocks. Readiness is the pid file.
    SCRIPT = (
        "#!/bin/sh\n"
        "(trap '' TERM; echo $$ > \"$PIDFILE\"; exec sleep 300) &\n"
        "while [ ! -s \"$PIDFILE\" ]; do sleep 0.05; done\n"
        "if [ \"$MODE\" = hang ]; then sleep 300; fi\n"
    )

    def run_case(self, mode, use_pty, timeout=1.0):
        with tempfile.TemporaryDirectory() as temp:
            binary = Path(temp) / "child"
            binary.write_text(self.SCRIPT)
            binary.chmod(0o755)
            pidfile = Path(temp) / "grandchild.pid"
            env = {"PATH": os.environ["PATH"], "PIDFILE": str(pidfile), "MODE": mode}
            started = time.monotonic()
            outcome = None
            try:
                outcome = DIFFERENTIAL_PROCESS.run_child(binary, (), env, None, use_pty, timeout=timeout)
            except subprocess.TimeoutExpired as error:
                outcome = error
            elapsed = time.monotonic() - started
            pid = int(pidfile.read_text())
            return outcome, elapsed, pid

    def assert_dead(self, pid):
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                return
            time.sleep(0.05)
        os.kill(pid, 9)
        self.fail(f"grandchild {pid} outlived its case")

    def test_hung_children_time_out_and_their_group_is_killed(self):
        for use_pty in (True, False):
            with self.subTest(pty=use_pty):
                outcome, elapsed, pid = self.run_case("hang", use_pty)
                self.assertIsInstance(outcome, subprocess.TimeoutExpired)
                self.assertLess(elapsed, 5)
                self.assert_dead(pid)

    def test_grandchild_holding_the_terminal_cannot_stall_a_finished_leader(self):
        for use_pty in (True, False):
            with self.subTest(pty=use_pty):
                outcome, elapsed, pid = self.run_case("exit", use_pty, timeout=5.0)
                self.assertIsInstance(outcome, subprocess.CompletedProcess)
                self.assertEqual(outcome.returncode, 0)
                self.assertLess(elapsed, 4)
                self.assert_dead(pid)

    def test_run_routes_through_the_deadline_runner(self):
        with mock.patch.object(DIFFERENTIAL, "run_child", return_value="sentinel") as run_child:
            self.assertEqual(DIFFERENTIAL.run(Path("bin"), ("a",), {}, b"in", True), "sentinel")
        run_child.assert_called_once_with(Path("bin"), ("a",), {}, b"in", True)


class InstallAtimePlatformTests(unittest.TestCase):
    def test_go_install_atime_support_matches_build_tags(self):
        for goos in ("linux", "darwin"):
            with self.subTest(goos=goos):
                self.assertTrue(DIFFERENTIAL.go_reports_install_atime(goos))
        for goos in ("win32", "windows", "freebsd", "openbsd"):
            with self.subTest(goos=goos):
                self.assertFalse(DIFFERENTIAL.go_reports_install_atime(goos))


class FixtureRootNormalizationTests(unittest.TestCase):
    def test_normalizes_raw_and_json_escaped_root_prefix(self):
        root = Path(r"C:\tmp\go")
        raw = (str(root) + r"\config\file").encode()
        escaped = json.dumps(str(root) + r"\config\file").encode()
        self.assertEqual(
            DIFFERENTIAL.normalize_fixture_root(raw, root),
            b"<root>\\config\\file",
        )
        self.assertEqual(
            DIFFERENTIAL.normalize_fixture_root(escaped, root),
            b'"<root>\\\\config\\\\file"',
        )

    def test_binds_owned_roots_inside_quoted_json_errors_without_hiding_error_changes(self):
        first_root = Path(r"C:\owned-fixture-a")
        second_root = Path(r"C:\owned-fixture-b")

        def error(root, token="The system cannot find the path specified."):
            path = str(root) + r"\receiving sources\tools\go"
            quoted = json.dumps(path)
            return json.dumps({"error": f"exec: {quoted}: GetFileAttributesEx {path}: {token}",
                               "unowned": r"D:\unrelated\tools\go"}).encode()

        first = DIFFERENTIAL.normalize_fixture_root(error(first_root), first_root)
        second = DIFFERENTIAL.normalize_fixture_root(error(second_root), second_root)
        self.assertEqual(first, second)
        self.assertIn(b'D:\\\\unrelated\\\\tools\\\\go', first)
        self.assertNotEqual(first, DIFFERENTIAL.normalize_fixture_root(
            error(second_root, "different error cause"), second_root))
        self.assertNotEqual(first, DIFFERENTIAL.normalize_fixture_root(error(second_root), first_root))

    def test_normalizes_only_random_atomic_rename_source_suffix(self):
        go_error = b"rename C:\\config.toml.tmp-239445890 C:\\config.toml: Access is denied."
        rust_error = b"rename C:\\config.toml.tmp-r4nd0m C:\\config.toml: Access is denied."
        expected = b"rename C:\\config.toml.tmp-<random> C:\\config.toml: Access is denied."
        self.assertEqual(DIFFERENTIAL.normalize_atomic_tempfile(go_error), expected)
        self.assertEqual(DIFFERENTIAL.normalize_atomic_tempfile(rust_error), expected)


class _NoServer:
    def __enter__(self):
        return "http://127.0.0.1:0"

    def __exit__(self, *_args):
        return None


class InjectedTimeoutTests(unittest.TestCase):
    """A hung child must not discard comparison failures collected before it."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.bins = Path(tmp.name)
        for name in ("go-bin", "rust-bin"):
            (self.bins / name).write_bytes(name.encode())

    def run_main(self, journal_root=None):
        cases = (
            DIFFERENTIAL.Case("tmo_first_mismatch", ("one",)),
            DIFFERENTIAL.Case("tmo_second_hangs", ("two",)),
            DIFFERENTIAL.Case("tmo_third_matches", ("three",)),
        )
        seen = []

        def fake_run(binary, argv, env, stdin=None, use_pty=False):
            seen.append((Path(binary).name, argv[0]))
            if argv[0] == "two" and Path(binary).name == "rust-bin":
                raise subprocess.TimeoutExpired([str(binary), *argv], 10)
            out = b"rust\n" if argv[0] == "one" and Path(binary).name == "rust-bin" else b"same\n"
            return subprocess.CompletedProcess([str(binary), *argv], 0, out, b"")

        env = {k: v for k, v in os.environ.items() if k != "SYMBRAIN_DIFFERENTIAL_CASE_PREFIX"}
        if journal_root is not None:
            env["SYMBRAIN_DIFFERENTIAL_JOURNAL"] = str(journal_root)
        else:
            env.pop("SYMBRAIN_DIFFERENTIAL_JOURNAL", None)
        stdout, stderr = io.StringIO(), io.StringIO()
        with mock.patch.object(DIFFERENTIAL, "CASES", cases), \
                mock.patch.object(DIFFERENTIAL, "run", fake_run), \
                mock.patch.object(DIFFERENTIAL, "ensure_external_environment", lambda _f: None), \
                mock.patch.object(DIFFERENTIAL, "ReleaseFixtureServer", _NoServer), \
                mock.patch.object(sys, "argv", ["rust-differential.py", str(self.bins / "go-bin"), str(self.bins / "rust-bin")]), \
                mock.patch.dict(os.environ, env, clear=True), \
                contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            code = DIFFERENTIAL.main()
        return code, stdout.getvalue(), stderr.getvalue(), seen

    def test_timeout_keeps_earlier_failures_and_still_fails(self):
        code, stdout, stderr, seen = self.run_main()
        self.assertEqual(code, 1)
        self.assertIn("tmo_first_mismatch: Go=", stderr)
        lines = [line for line in stderr.splitlines() if line.startswith("TIMEOUT case=tmo_second_hangs ")]
        self.assertEqual(len(lines), 1, stderr)
        self.assertIn("timeout=10s", lines[0])
        # The run continues after the hung case and never reports a clean pass.
        self.assertIn("PASS tmo_third_matches", stdout)
        self.assertIn(("rust-bin", "three"), seen)
        self.assertNotIn("parity cases passed", stdout)
        self.assertNotIn("PASS tmo_second_hangs", stdout)

    def test_timeout_is_journaled_per_case_with_distinct_root(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "journal"
            code, _stdout, stderr, _seen = self.run_main(root)
            self.assertEqual(code, 1)
            rows = [json.loads(line) for line in (root / "phases.jsonl").read_text().splitlines()]
            timeouts = [row for row in rows if row["phase"] == "child_timeout"]
            self.assertEqual([row["case"] for row in timeouts], ["tmo_second_hangs"])
            self.assertEqual(timeouts[0]["runtime"], "Rust")
            self.assertIn("TIMEOUT case=tmo_second_hangs ", stderr)
            # A second replay must not reuse the root (no silent overwrite).
            with self.assertRaises(FileExistsError):
                self.run_main(root)

    def test_unexpected_abort_still_emits_collected_failures(self):
        cases = (
            DIFFERENTIAL.Case("abort_first_mismatch", ("one",)),
            DIFFERENTIAL.Case("abort_second_boom", ("two",)),
        )

        def fake_run(binary, argv, env, stdin=None, use_pty=False):
            if argv[0] == "two":
                raise RuntimeError("boom")
            out = b"rust\n" if Path(binary).name == "rust-bin" else b"go\n"
            return subprocess.CompletedProcess([str(binary), *argv], 0, out, b"")

        stderr = io.StringIO()
        with mock.patch.object(DIFFERENTIAL, "CASES", cases), \
                mock.patch.object(DIFFERENTIAL, "run", fake_run), \
                mock.patch.object(DIFFERENTIAL, "ensure_external_environment", lambda _f: None), \
                mock.patch.object(DIFFERENTIAL, "ReleaseFixtureServer", _NoServer), \
                mock.patch.object(sys, "argv", ["rust-differential.py", str(self.bins / "go-bin"), str(self.bins / "rust-bin")]), \
                mock.patch.dict(os.environ, {k: v for k, v in os.environ.items()
                                             if not k.startswith("SYMBRAIN_DIFFERENTIAL")}, clear=True), \
                contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(stderr):
            with self.assertRaises(RuntimeError):
                DIFFERENTIAL.main()
        self.assertIn("abort_first_mismatch: Go=", stderr.getvalue())


if __name__ == "__main__":
    unittest.main()
