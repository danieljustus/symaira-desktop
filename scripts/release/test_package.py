"""Checks for scripts/release/package.py: the produced archive satisfies the
member contract, is byte-reproducible, and each contract violation fails."""
import io
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import package  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]


def fake_binary(directory: Path, name: str, version: str) -> Path:
    path = directory / name
    # Like the real symdesk, the script answers under the name it was invoked as.
    # Brain prints toolchain and platform lines after the name line.
    path.write_text(f"#!/bin/sh\necho \"$(basename \"$0\") {version}\"\necho \"  rust    1.98\"\n")
    path.chmod(0o755)
    return path


class PackageTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.bins = {n: fake_binary(self.dir, n, "1.2.3") for n in package.BINARIES}

    def tearDown(self):
        self.tmp.cleanup()

    def build(self, os_name="linux", arch="arm64", out="out"):
        return package.build_archive(ROOT, "1.2.3", os_name, arch, self.bins, self.dir / out, 0)

    def test_archive_matches_contract_and_is_reproducible(self):
        first = self.build()
        second = self.build(out="again")
        self.assertEqual(first.name, "symaira_1.2.3_linux_arm64.tar.gz")
        self.assertEqual(first.read_bytes(), second.read_bytes())
        self.assertEqual(package.verify_archive(first, "1.2.3", run=False), [])
        with tarfile.open(first) as tar:
            self.assertEqual([m.name for m in tar.getmembers()], ["LICENSE", "README.md", "VAULT.md", "symaira", "symdesk", "symbrain", "symroom"])
            for name in ("symdesk", "symbrain", "symroom"):
                link = tar.getmember(name)
                self.assertTrue(link.issym())
                self.assertEqual(link.linkname, "symaira")
            self.assertTrue(tar.getmember("symaira").isreg())

    def test_version_check_runs_host_binaries(self):
        host = package.host_target()
        if host not in package.TARGETS:
            self.skipTest("host is outside the release scope")
        path = self.build(*host)
        self.assertEqual(package.verify_archive(path, "1.2.3", run=True), [])
        self.bins["symaira"].write_text("#!/bin/sh\necho \"$(basename \"$0\") 0.0.0\"\n")
        bad = self.build(*host, out="bad")
        errors = package.verify_archive(bad, "1.2.3", run=True)
        self.assertTrue(any("`symaira version`" in e for e in errors), errors)
        self.assertTrue(any("`symdesk version`" in e for e in errors), errors)
        self.assertTrue(any("`symbrain version`" in e for e in errors), errors)
        self.assertTrue(any("`symroom version`" in e for e in errors), errors)

    def rewrite(self, path: Path, mutate) -> Path:
        with tarfile.open(path) as tar:
            members = [(m, tar.extractfile(m).read()) for m in tar.getmembers()]  # type: ignore[union-attr]
        members = mutate(members)
        out = self.dir / "mutated" / path.name
        out.parent.mkdir(exist_ok=True)
        with tarfile.open(out, "w:gz") as tar:
            for info, data in members:
                tar.addfile(info, io.BytesIO(data))
        return out

    def test_violations_fail(self):
        good = self.build()

        def extra(members):
            info = tarfile.TarInfo("symdesk-go")
            info.size, info.mode = 1, 0o755
            return members + [(info, b"x")]

        def missing(members):
            return [m for m in members if m[0].name != "VAULT.md"]

        def mode(members):
            for info, _ in members:
                if info.name == "symaira":
                    info.mode = 0o644
            return members

        def thin_alias(members):
            # A separately shipped alias binary instead of the symlink.
            for info, _ in members:
                if info.name == "symroom":
                    info.type, info.linkname, info.size = tarfile.REGTYPE, "", 1
            return [(i, b"x" if i.name == "symroom" else d) for i, d in members]

        for mutate, needle in ((extra, "members"), (missing, "members"), (mode, "mode"), (thin_alias, "symlink")):
            errors = package.verify_archive(self.rewrite(good, mutate), "1.2.3", run=False)
            self.assertTrue(any(needle in e for e in errors), (mutate.__name__, errors))
        renamed = good.with_name("symaira_1.2.4_linux_arm64.tar.gz")
        good.rename(renamed)
        self.assertTrue(package.verify_archive(renamed, "1.2.3", run=False))
        intel = self.dir / "symaira_1.2.3_darwin_amd64.tar.gz"
        renamed.rename(intel)
        self.assertTrue(any("platform scope" in e for e in package.verify_archive(intel, "1.2.3", run=False)))

    def test_checksums_and_formula(self):
        out = self.dir / "dist"
        for target in package.TARGETS:
            package.build_archive(ROOT, "1.2.3", *target, self.bins, out, 0)
        sums = package.write_checksums(out)
        lines = sums.read_text().splitlines()
        self.assertEqual(len(lines), 3)
        self.assertEqual([l.split("  ")[1] for l in lines], sorted(l.split("  ")[1] for l in lines))
        formula = package.render_formula("1.2.3", sums)
        for line in lines:
            digest, name = line.split("  ")
            self.assertIn(f'sha256 "{digest}"', formula)
            self.assertIn(f"/releases/download/v1.2.3/{name}", formula)
        self.assertNotIn("darwin_amd64", formula)
        self.assertIn("class Symaira < Formula", formula)
        self.assertIn('bin.install "symaira"', formula)
        self.assertIn('bin.install_symlink "symaira" => "symdesk"', formula)
        self.assertIn('bin.install_symlink "symaira" => "symbrain"', formula)
        self.assertIn('bin.install_symlink "symaira" => "symroom"', formula)
        # brew audit --strict: the version comes from the URLs only.
        self.assertNotRegex(formula, r'(?m)^\s*version "')


    # --- unified release set (Desktop 3 + Brain 6 archives, one checksums.txt) ---

    BRAIN = ("symbrain", "symbrowse")

    def unified_dir(self, version="1.2.3") -> Path:
        out = self.dir / "unified"
        for target in package.TARGETS:
            package.build_archive(ROOT, version, *target, self.bins, out, 0)
            for product in self.BRAIN:
                (out / f"{product}_{version}_{target[0]}_{target[1]}.tar.gz").write_bytes(f"{product} {target}".encode())
        return out

    def test_unified_names_are_nine_archives_with_the_three_products(self):
        names = package.unified_archive_names("1.2.3")
        self.assertEqual(len(names), 9)
        self.assertEqual({n.split("_")[0] for n in names}, {"symaira", "symbrain", "symbrowse"})
        self.assertIn("symbrowse_1.2.3_darwin_arm64.tar.gz", names)
        self.assertNotIn("symbrain_1.2.3_darwin_amd64.tar.gz", names)

    def test_combined_checksums_cover_all_nine_archives_sorted(self):
        out = self.unified_dir()
        sums = package.write_checksums(out)
        lines = sums.read_text().splitlines()
        self.assertEqual(len(lines), 9)
        names = [l.split("  ")[1] for l in lines]
        self.assertEqual(names, sorted(names))
        for line in lines:
            digest, name = line.split("  ")
            self.assertEqual(digest, package.sha256(out / name))
        self.assertEqual(package.verify_release_set("1.2.3", out), [])
        self.assertEqual(package.main(["verify-set", "--version", "1.2.3", str(out)]), 0)

    def test_verify_set_counts_every_missing_or_extra_archive(self):
        out = self.unified_dir()
        package.write_checksums(out)
        (out / "symbrowse_1.2.3_linux_arm64.tar.gz").unlink()
        (out / "symaira_1.2.3_darwin_amd64.tar.gz").write_bytes(b"x")
        problems = package.verify_release_set("1.2.3", out)
        self.assertIn("missing archive symbrowse_1.2.3_linux_arm64.tar.gz", problems)
        self.assertIn("unexpected archive symaira_1.2.3_darwin_amd64.tar.gz", problems)
        self.assertEqual(package.main(["verify-set", "--version", "1.2.3", str(out)]), 1)

    def test_verify_set_rejects_stale_tampered_unsorted_and_missing_checksums(self):
        out = self.unified_dir()
        self.assertEqual(package.verify_release_set("1.2.3", out), ["missing checksums.txt"])
        sums = package.write_checksums(out)
        original = sums.read_text()
        # Desktop-only checksums written before the Brain archives arrived
        sums.write_text("".join(l + "\n" for l in original.splitlines() if l.endswith("sym.tar.gz") or "symaira_" in l))
        self.assertTrue(any(p.startswith("checksums.txt lists") for p in package.verify_release_set("1.2.3", out)))
        sums.write_text(original)
        (out / "symbrain_1.2.3_linux_amd64.tar.gz").write_bytes(b"tampered")
        self.assertIn("symbrain_1.2.3_linux_amd64.tar.gz: checksum mismatch", package.verify_release_set("1.2.3", out))
        (out / "symbrain_1.2.3_linux_amd64.tar.gz").write_bytes(b"symbrain " + str(("linux", "amd64")).encode())
        sums.write_text("".join(sorted(original.splitlines(keepends=True), reverse=True)))
        self.assertIn("checksums.txt is not sorted by name", package.verify_release_set("1.2.3", out))

    def test_verify_set_ignores_signatures_sboms_and_app_assets(self):
        out = self.unified_dir()
        package.write_checksums(out)
        for extra in ("symbrain_1.2.3_linux_amd64.tar.gz.sbom.json", "checksums.txt.sig", "checksums.txt.pem",
                      "Symaira-1.2.3-macos.dmg", "Symaira-1.2.3.zip"):
            (out / extra).write_bytes(b"x")
        self.assertEqual(package.verify_release_set("1.2.3", out), [])

    def test_desktop_verify_still_judges_only_symaira_desktop_archives(self):
        out = self.unified_dir()
        desktop = sorted(out.glob("symaira_*.tar.gz"))
        self.assertEqual(len(desktop), 3)
        self.assertEqual([e for p in desktop for e in package.verify_archive(p, "1.2.3", run=False)], [])
        brain = out / "symbrain_1.2.3_linux_amd64.tar.gz"
        self.assertTrue(package.verify_archive(brain, "1.2.3", run=False))  # a Brain archive is not a Desktop archive

    def test_formula_from_the_combined_checksums_uses_only_desktop_urls(self):
        out = self.unified_dir()
        sums = package.write_checksums(out)
        formula = package.render_formula("1.2.3", sums)
        self.assertEqual(formula.count('url "https://github.com/danieljustus/symaira/releases/download/v1.2.3/symaira_1.2.3_'), 3)
        self.assertNotIn("symbrain_", formula)
        self.assertNotIn("symbrowse_", formula)
        for name in sorted(out.glob("symaira_*")):
            self.assertIn(f'sha256 "{package.sha256(name)}"', formula)
        # The retired formulae leave bin/symbrain and bin/symdesk links behind;
        # Homebrew only overwrites a conflicting prefix path when it is listed.
        self.assertIn('  link_overwrite "bin/symbrain"\n', formula)
        self.assertIn('  link_overwrite "bin/symdesk"\n', formula)

    # --- app ZIP and DMG in the signed checksums.txt (A2.5 review I1) ---

    def app_dir(self, version="1.2.3") -> Path:
        out = self.unified_dir(version)
        package.write_checksums(out)
        (out / f"Symaira-{version}.zip").write_bytes(b"zip bytes")
        (out / f"Symaira-{version}-macos.dmg").write_bytes(b"dmg bytes")
        return out

    def test_app_checksums_add_the_zip_and_the_dmg_sorted_and_keep_the_nine_archives(self):
        out = self.app_dir()
        sums = out / "checksums.txt"
        before = sums.read_text().splitlines()
        package.add_app_checksums("1.2.3", sums, out)
        lines = sums.read_text().splitlines()
        names = [l.split("  ")[1] for l in lines]
        self.assertEqual(len(lines), 11)
        self.assertEqual(names, sorted(names))
        self.assertIn(f"{package.sha256(out / 'Symaira-1.2.3.zip')}  Symaira-1.2.3.zip", lines)
        self.assertIn(f"{package.sha256(out / 'Symaira-1.2.3-macos.dmg')}  Symaira-1.2.3-macos.dmg", lines)
        for line in before:
            self.assertIn(line, lines)
        self.assertEqual(package.verify_app_checksums("1.2.3", sums, out), [])
        # The set check still passes with the app lines in the file.
        self.assertEqual(package.verify_release_set("1.2.3", out), [])
        self.assertEqual(package.main(["verify-app-checksums", "--version", "1.2.3", "--checksums", str(sums), str(out)]), 0)

    def test_adding_the_app_checksums_twice_replaces_instead_of_duplicating(self):
        out = self.app_dir()
        sums = out / "checksums.txt"
        package.add_app_checksums("1.2.3", sums, out)
        (out / "Symaira-1.2.3.zip").write_bytes(b"rebuilt zip")
        package.add_app_checksums("1.2.3", sums, out)
        names = [l.split("  ")[1] for l in sums.read_text().splitlines()]
        self.assertEqual(len(names), len(set(names)))
        self.assertEqual(package.verify_app_checksums("1.2.3", sums, out), [])

    def test_missing_app_asset_is_refused_when_adding(self):
        out = self.app_dir()
        (out / "Symaira-1.2.3.zip").unlink()
        with self.assertRaises(SystemExit):
            package.add_app_checksums("1.2.3", out / "checksums.txt", out)

    def test_verify_app_checksums_rejects_missing_line_mismatch_and_wrong_version(self):
        out = self.app_dir()
        sums = out / "checksums.txt"
        # Nine-archive file written before the app job: no ZIP line.
        problems = package.verify_app_checksums("1.2.3", sums, out)
        self.assertIn("checksums.txt has no line for Symaira-1.2.3.zip", problems)
        self.assertEqual(package.main(["verify-app-checksums", "--version", "1.2.3", "--checksums", str(sums), str(out)]), 1)
        package.add_app_checksums("1.2.3", sums, out)
        (out / "Symaira-1.2.3.zip").write_bytes(b"tampered zip")
        self.assertIn("Symaira-1.2.3.zip: checksum mismatch", package.verify_app_checksums("1.2.3", sums, out))
        self.assertIn("Symaira-1.2.4.zip" , " ".join(package.verify_app_checksums("1.2.4", sums, out)))

    def test_verify_set_rejects_a_foreign_extra_line_but_not_the_app_lines(self):
        out = self.app_dir()
        sums = out / "checksums.txt"
        package.add_app_checksums("1.2.3", sums, out)
        with open(sums, "a") as handle:
            handle.write("0" * 64 + "  Other-1.2.3.zip\n")
        self.assertTrue(any(p.startswith("checksums.txt lists") for p in package.verify_release_set("1.2.3", out)))

    def test_formula_ignores_the_app_lines(self):
        out = self.app_dir()
        sums = out / "checksums.txt"
        package.add_app_checksums("1.2.3", sums, out)
        formula = package.render_formula("1.2.3", sums)
        self.assertNotIn("Symaira-1.2.3.zip", formula)
        self.assertNotIn("macos.dmg", formula)


if __name__ == "__main__":
    unittest.main()
