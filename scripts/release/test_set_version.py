"""Checks for scripts/release/set_version.py: every version site moves together.

The tests copy the real site files of this tree into a scratch directory, so a
site that moves or changes shape fails here before a release does.
"""
import contextlib
import io
import re
import shutil
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import set_version  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]


def site_files() -> list[str]:
    files = {site.path for site in set_version.SITES} | {set_version.PIN_PATH, *set_version.LOCKS}
    files |= {str(path.relative_to(ROOT)) for path in ROOT.glob(set_version.BRAIN_CRATES_GLOB)}
    return sorted(files)


def quiet_main(argv):
    with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
        return set_version.main(argv)


class SetVersionTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        for rel in site_files():
            target = self.root / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / rel, target)

    def tearDown(self):
        self.tmp.cleanup()

    def snapshot(self) -> dict[str, str]:
        return {rel: (self.root / rel).read_text() for rel in site_files()}

    def test_every_site_pattern_matches_the_real_tree(self):
        found = set_version.apply(self.root, "0.0.0", write=False)
        self.assertGreaterEqual(len(found), 16)
        self.assertEqual(self.snapshot(), {rel: (ROOT / rel).read_text() for rel in site_files()})

    def test_setting_a_version_moves_every_site_and_check_agrees(self):
        self.assertNotEqual(quiet_main(["--root", str(self.root), "--check", "9.8.7"]), 0)
        self.assertEqual(quiet_main(["--root", str(self.root), "9.8.7"]), 0)
        self.assertEqual(quiet_main(["--root", str(self.root), "--check", "9.8.7"]), 0)
        self.assertEqual(set_version.stale_sites(self.root, "9.8.7"), [])
        self.assertTrue(set_version.stale_sites(self.root, "9.8.8"))

    def test_second_run_is_idempotent(self):
        quiet_main(["--root", str(self.root), "9.8.7"])
        first = self.snapshot()
        quiet_main(["--root", str(self.root), "9.8.7"])
        self.assertEqual(first, self.snapshot())

    def test_brain_workspace_pins_cutover_and_locks_follow(self):
        quiet_main(["--root", str(self.root), "9.8.7-rc.1"])
        cargo = (self.root / "Cargo.toml").read_text()
        self.assertRegex(cargo, r'\[workspace\.package\]\n(?:#[^\n]*\n)*version = "9\.8\.7-rc\.1"')
        self.assertEqual(len(re.findall(r'version = "9\.8\.7-rc\.1", path = "brain/rust/', cargo)), 19)
        self.assertIn('version = "=9.8.7-rc.1"', (self.root / "brain/browse/crates/symbrowse-cli/Cargo.toml").read_text())
        self.assertIn('version = "9.8.7-rc.1", path = "../rust/symbrain-mcp"', (self.root / "brain/fuzz/Cargo.toml").read_text())
        lock = (self.root / "Cargo.lock").read_text()
        names = set_version.workspace_crates(self.root)
        self.assertEqual(len(names), 20)
        for name in names:
            self.assertRegex(lock, rf'name = "{re.escape(name)}"\nversion = "9\.8\.7-rc\.1"')
        # Desktop's crates share the root lock and keep their literal version.
        for name in ("symdesk-cli", "symdesk-core", "symroom-cli"):
            self.assertRegex(lock, rf'name = "{re.escape(name)}"\nversion = "0\.0\.0"')

    def test_registry_packages_keep_their_versions_in_the_locks(self):
        before = (self.root / "Cargo.lock").read_text()
        registry = re.findall(r'name = "([^"]+)"\nversion = "([^"]+)"\nsource = ', before)
        self.assertTrue(registry)
        quiet_main(["--root", str(self.root), "9.8.7"])
        after = (self.root / "Cargo.lock").read_text()
        self.assertEqual(registry, re.findall(r'name = "([^"]+)"\nversion = "([^"]+)"\nsource = ', after))

    def test_desktop_sites_and_readmes_follow(self):
        quiet_main(["--root", str(self.root), "9.8.7"])
        self.assertEqual(len(re.findall(r'MARKETING_VERSION: "9\.8\.7"', (self.root / "project.yml").read_text())), 4)
        self.assertEqual(len(re.findall(r"MARKETING_VERSION = 9\.8\.7;", (self.root / "SymDesk.xcodeproj/project.pbxproj").read_text())), 8)
        self.assertIn('version: "9.8.7"', (self.root / "home-assistant-addon/symdesk/config.yaml").read_text())
        readme = (self.root / "README.md").read_text()
        for needle in ("VERSION=9.8.7\n", "IOS_VERSION=9.8.7 \\\n", '"version":"9.8.7"'):
            self.assertIn(needle, readme)
        self.assertIn("`v9.8.7` released", (self.root / "brain/README.md").read_text())

    def test_a_site_that_moved_fails_loudly(self):
        path = self.root / "brain/fuzz/Cargo.toml"
        path.write_text(path.read_text().replace("symbrain-mcp", "symbrain-moved"))
        with self.assertRaisesRegex(SystemExit, "brain/fuzz pin"):
            set_version.apply(self.root, "9.8.7", write=False)

    def test_groups_can_be_checked_and_compared_separately(self):
        # Since v0.17.0 both groups read one version; move Desktop's sites in the
        # scratch tree so the group-scoped checks still see two values.
        for site in set_version.SITES:
            if set_version.group_of(f"{site.path} :: {site.note}") == "desktop":
                path = self.root / site.path
                path.write_text(set_version.rewrite(path.read_text(), site.regex(), "0.16.9")[0])
        desktop = set_version.apply(self.root, "0.0.0", write=False)["project.yml :: Desktop app targets (SymDesk, SymDeskMobile, extensions)"][0]
        brain = set_version.apply(self.root, "0.0.0", write=False)["Cargo.toml :: Brain [workspace.package] version (root workspace)"][0]
        self.assertEqual(quiet_main(["--root", str(self.root), "--check", "--group", "desktop", desktop]), 0)
        self.assertEqual(quiet_main(["--root", str(self.root), "--check", "--group", "brain", brain]), 0)
        self.assertNotEqual(quiet_main(["--root", str(self.root), "--check", "--group", "brain", desktop]), 0)
        self.assertEqual(quiet_main(["--root", str(self.root), "--consistent", "--group", "brain"]), 0)
        self.assertEqual(quiet_main(["--root", str(self.root), "--consistent", "--group", "desktop"]), 0)
        path = self.root / "brain/fuzz/Cargo.toml"
        path.write_text(path.read_text().replace(f'version = "{brain}"', 'version = "0.0.1"'))
        self.assertNotEqual(quiet_main(["--root", str(self.root), "--consistent", "--group", "brain"]), 0)
        self.assertEqual(quiet_main(["--root", str(self.root), "--consistent", "--group", "desktop"]), 0)

    def test_invalid_versions_are_rejected(self):
        for bad in ("v1.2.3", "1.2", "latest", ""):
            with self.subTest(bad), self.assertRaises(SystemExit), contextlib.redirect_stderr(io.StringIO()):
                quiet_main(["--root", str(self.root), bad])

    def test_the_tree_itself_is_not_modified_by_list(self):
        before = self.snapshot()
        self.assertEqual(quiet_main(["--root", str(self.root), "--list"]), 0)
        self.assertEqual(before, self.snapshot())


if __name__ == "__main__":
    unittest.main()
