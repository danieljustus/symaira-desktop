#!/usr/bin/env python3
"""Rust release packaging that replaces GoReleaser (DIST-001/002).

The archive contract is the one GoReleaser shipped up to v0.12.2, read back
from the published assets: one flat `.tar.gz` per target named
`symaira_<version>_<os>_<arch>.tar.gz` with exactly the members
LICENSE, README.md, VAULT.md (0644), symaira (0755), and the symlinks symdesk,
symbrain and symroom, all pointing to symaira (N2a: aliases print one stderr
deprecation line), plus a `checksums.txt` of `<sha256>  <name>` lines sorted by
name, and the Homebrew formula `symaira` that installs symaira and the three
links. Product contract revision 8: no separately shipped module binary inside
a product.

Subcommands:
  archive   build one archive from the symaira release binary
  verify    check an archive against the member contract (and run `version`)
  checksums write checksums.txt for every archive in a directory
  formula   render Formula/symaira.rb from checksums.txt
  add-app-checksums / verify-app-checksums
            add / check the app ZIP and DMG lines in checksums.txt (the in-app
            updater verifies `Symaira-<v>.zip` against that line)
  verify-set  check the complete unified release set in a directory: the three
            symaira archives plus the six Brain archives (symbrain and
            symbrowse), one combined checksums.txt, nothing else

One `v*` tag publishes Desktop and Brain together, so `checksums` runs over a
directory that holds all nine archives (and later the DMG/zip) and writes one
file. The Brain archives are built and verified by brain/scripts/rust-release;
this module only knows their names.
"""
from __future__ import annotations

import argparse
import gzip
import hashlib
import io
import os
import platform
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

PROJECT = "symaira"
DOCS = ("LICENSE", "README.md", "VAULT.md")
BINARIES = ("symaira",)
# Archive members that are symlinks to a sibling binary: name -> target.
# v0.17.0 keeps the old names as hidden aliases; removal is v0.18.0 (N2a).
LINKS = {"symdesk": "symaira", "symbrain": "symaira", "symroom": "symaira"}
# Platform scope 2026-10-29 (#1364): macOS arm64 plus Linux amd64/arm64.
TARGETS = {
    ("darwin", "arm64"): "aarch64-apple-darwin",
    ("linux", "amd64"): "x86_64-unknown-linux-musl",
    ("linux", "arm64"): "aarch64-unknown-linux-musl",
}
REPO_URL = "https://github.com/danieljustus/symaira"
# Brain archives shipped in the same release (brain/scripts/rust-release/package.py).
BRAIN_PRODUCTS = ("symbrain", "symbrowse")


def archive_name(version: str, os_name: str, arch: str) -> str:
    return f"{PROJECT}_{version}_{os_name}_{arch}.tar.gz"


def _member(name: str, data: bytes, mode: int, mtime: int) -> tuple[tarfile.TarInfo, bytes]:
    info = tarfile.TarInfo(name)
    info.size = len(data)
    info.mode = mode
    info.mtime = mtime
    info.uid = info.gid = 0
    info.uname = info.gname = ""
    info.type = tarfile.REGTYPE
    return info, data


def _link_member(name: str, target: str, mtime: int) -> tuple[tarfile.TarInfo, bytes]:
    info = tarfile.TarInfo(name)
    info.size = 0
    info.mode = 0o755
    info.mtime = mtime
    info.uid = info.gid = 0
    info.uname = info.gname = ""
    info.type = tarfile.SYMTYPE
    info.linkname = target
    return info, b""


def build_archive(root: Path, version: str, os_name: str, arch: str,
                  binaries: dict[str, Path], out_dir: Path, mtime: int) -> Path:
    if (os_name, arch) not in TARGETS:
        raise SystemExit(f"unsupported target {os_name}/{arch}")
    members = [_member(doc, (root / doc).read_bytes(), 0o644, mtime) for doc in DOCS]
    for name in BINARIES:
        members.append(_member(name, binaries[name].read_bytes(), 0o755, mtime))
    for name, target in LINKS.items():
        members.append(_link_member(name, target, mtime))
    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w", format=tarfile.PAX_FORMAT) as tar:
        for info, data in members:
            tar.addfile(info, io.BytesIO(data))
    out_dir.mkdir(parents=True, exist_ok=True)
    path = out_dir / archive_name(version, os_name, arch)
    # mtime=0 in the gzip header keeps the archive byte-reproducible.
    with open(path, "wb") as handle, gzip.GzipFile(filename="", mode="wb", fileobj=handle, mtime=0) as gz:
        gz.write(raw.getvalue())
    return path


def host_target() -> tuple[str, str] | None:
    system = {"Darwin": "darwin", "Linux": "linux"}.get(platform.system())
    machine = {"arm64": "arm64", "aarch64": "arm64", "x86_64": "amd64", "AMD64": "amd64"}.get(platform.machine())
    return (system, machine) if system and machine else None


def verify_archive(path: Path, version: str, run: bool) -> list[str]:
    errors: list[str] = []
    stem = path.name
    parts = stem.removesuffix(".tar.gz").split("_")
    if not stem.endswith(".tar.gz") or len(parts) != 4 or parts[0] != PROJECT or parts[1] != version:
        return [f"{stem}: name does not match {PROJECT}_{version}_<os>_<arch>.tar.gz"]
    target = (parts[2], parts[3])
    if target not in TARGETS:
        errors.append(f"{stem}: target {target} is outside the supported platform scope")
    with tarfile.open(path) as tar:
        members = tar.getmembers()
        names = [m.name for m in members]
        expected = list(DOCS + BINARIES + tuple(LINKS))
        if sorted(names) != sorted(expected) or len(names) != len(set(names)):
            errors.append(f"{stem}: members {names}, want exactly {expected}")
        for m in members:
            want = 0o755 if m.name in BINARIES or m.name in LINKS else 0o644
            if m.name in LINKS:
                if not m.issym() or m.linkname != LINKS[m.name]:
                    errors.append(f"{stem}: {m.name} must be a symlink to {LINKS[m.name]}")
            elif not m.isreg():
                errors.append(f"{stem}: {m.name} is not a regular file")
            if m.mode & 0o7777 != want:
                errors.append(f"{stem}: {m.name} mode {oct(m.mode)}, want {oct(want)}")
        if run and not errors and target == host_target():
            with tempfile.TemporaryDirectory() as tmp:
                # Members were checked above: exact names, regular files only.
                # The filter argument needs Python >= 3.11.4 / 3.12.
                if hasattr(tarfile, "data_filter"):
                    tar.extractall(tmp, filter="data")
                else:
                    tar.extractall(tmp)  # noqa: S202 - members validated above
                for name in BINARIES + tuple(LINKS):
                    out = subprocess.run([os.path.join(tmp, name), "version"], capture_output=True, text=True, timeout=60)
                    # Only the first line names the program; `symbrain version`
                    # adds toolchain and platform lines after it.
                    lines = out.stdout.strip().splitlines()
                    got = lines[0].strip() if lines else ""
                    if out.returncode != 0 or got != f"{name} {version}":
                        errors.append(f"{stem}: `{name} version` -> exit {out.returncode} {got!r}, want '{name} {version}'")
    return errors


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def write_checksums(directory: Path) -> Path:
    names = sorted(p.name for p in directory.iterdir() if p.name.endswith(".tar.gz") or p.name.endswith(".dmg") or p.name.endswith(".zip"))
    if not names:
        raise SystemExit(f"no release archives in {directory}")
    path = directory / "checksums.txt"
    path.write_text("".join(f"{sha256(directory / n)}  {n}\n" for n in names))
    return path


def app_asset_names(version: str) -> tuple[str, str]:
    """The macOS app assets that `release-macos-app` publishes: the update ZIP and the DMG."""
    return (f"Symaira-{version}.zip", f"Symaira-{version}-macos.dmg")


def _read_checksum_lines(path: Path) -> dict[str, str]:
    listed: dict[str, str] = {}
    for line in path.read_text().splitlines():
        digest, sep, name = line.partition("  ")
        if not sep or len(digest) != 64 or not name or name in listed:
            raise SystemExit(f"{path.name}: malformed or duplicate line {line!r}")
        listed[name] = digest
    return listed


def add_app_checksums(version: str, checksums: Path, directory: Path) -> Path:
    """Merge the app ZIP and DMG in `directory` into an existing checksums.txt.

    The in-app updater downloads `Symaira-<v>.zip` and checks it against its
    `checksums.txt` line before it extracts anything, so the ZIP must be in the
    same signed file as the nine archives. Both app assets are required; an
    older line for either is replaced; the result stays sorted by name.
    """
    listed = _read_checksum_lines(checksums)
    for name in app_asset_names(version):
        asset = directory / name
        if not asset.is_file():
            raise SystemExit(f"missing app asset {asset}")
        listed[name] = sha256(asset)
    checksums.write_text("".join(f"{listed[n]}  {n}\n" for n in sorted(listed)))
    return checksums


def verify_app_checksums(version: str, checksums: Path, directory: Path) -> list[str]:
    """Problems with the app lines of checksums.txt against the app assets in `directory`."""
    if not checksums.is_file():
        return ["missing checksums.txt"]
    try:
        listed = _read_checksum_lines(checksums)
    except SystemExit as error:
        return [str(error)]
    problems = []
    for name in app_asset_names(version):
        if name not in listed:
            problems.append(f"checksums.txt has no line for {name}")
        elif not (directory / name).is_file():
            problems.append(f"missing app asset {name}")
        elif listed[name] != sha256(directory / name):
            problems.append(f"{name}: checksum mismatch")
    if sorted(listed) != list(listed):
        problems.append("checksums.txt is not sorted by name")
    return problems


def unified_archive_names(version: str) -> set[str]:
    """Every tarball of one unified release: Desktop (3) plus both Brain products (6)."""
    names = {archive_name(version, os_name, arch) for os_name, arch in TARGETS}
    names |= {f"{product}_{version}_{os_name}_{arch}.tar.gz" for product in BRAIN_PRODUCTS for os_name, arch in TARGETS}
    return names


def verify_release_set(version: str, directory: Path) -> list[str]:
    """Contract violations of the combined asset set (names, one checksums.txt, digests)."""
    expected = unified_archive_names(version)
    present = {p.name for p in directory.iterdir() if p.name.endswith(".tar.gz")}
    problems = [f"missing archive {name}" for name in sorted(expected - present)]
    problems += [f"unexpected archive {name}" for name in sorted(present - expected)]
    sums = directory / "checksums.txt"
    if not sums.is_file():
        return problems + ["missing checksums.txt"]
    listed: dict[str, str] = {}
    for line in sums.read_text().splitlines():
        digest, sep, name = line.partition("  ")
        if not sep or len(digest) != 64 or name in listed:
            problems.append(f"checksums.txt: malformed or duplicate line {line!r}")
            continue
        listed[name] = digest
    # Once `release-macos-app` has published its assets, the same file also
    # carries the app ZIP and DMG lines; no other non-archive line is allowed.
    app_names = set(app_asset_names(version))
    archives = {name: digest for name, digest in listed.items() if name not in app_names}
    if set(archives) != present:
        problems.append(f"checksums.txt lists {sorted(archives)}, directory has {sorted(present)}")
    for name in sorted(present & set(archives)):
        if archives[name] != sha256(directory / name):
            problems.append(f"{name}: checksum mismatch")
    for name in sorted(app_names & set(listed) & {p.name for p in directory.iterdir()}):
        if listed[name] != sha256(directory / name):
            problems.append(f"{name}: checksum mismatch")
    if sorted(listed) != list(listed):
        problems.append("checksums.txt is not sorted by name")
    return problems


def render_formula(version: str, checksums: Path) -> str:
    sums = {}
    for line in checksums.read_text().splitlines():
        digest, _, name = line.partition("  ")
        sums[name] = digest

    def block(os_name: str, arch: str) -> str:
        name = archive_name(version, os_name, arch)
        if name not in sums:
            raise SystemExit(f"checksums.txt has no entry for {name}")
        return (f'      url "{REPO_URL}/releases/download/v{version}/{name}"\n'
                f'      sha256 "{sums[name]}"\n'
                "      define_method(:install) do\n"
                '        bin.install "symaira"\n'
                '        bin.install_symlink "symaira" => "symdesk"\n'
                '        bin.install_symlink "symaira" => "symbrain"\n'
                '        bin.install_symlink "symaira" => "symroom"\n'
                "      end\n")

    return ("# typed: false\n"
            "# frozen_string_literal: true\n\n"
            "# Generated by scripts/release/package.py in danieljustus/symaira. DO NOT EDIT.\n"
            "class Symaira < Formula\n"
            '  desc "Local-first markdown vault workspace: CLI and MCP server"\n'
            f'  homepage "{REPO_URL}"\n'
            # No `version` line: brew audit --strict rejects it as redundant
            # with the version scanned from the release URLs.
            '  license "Apache-2.0"\n\n'
            "  on_macos do\n"
            "    if Hardware::CPU.arm?\n" + block("darwin", "arm64") + "    end\n"
            "  end\n\n"
            "  on_linux do\n"
            "    if Hardware::CPU.intel? && Hardware::CPU.is_64_bit?\n" + block("linux", "amd64") + "    end\n"
            "    if Hardware::CPU.arm? && Hardware::CPU.is_64_bit?\n" + block("linux", "arm64") + "    end\n"
            "  end\n\n"
            '  conflicts_with "danieljustus/tap/symroom", because: "both install the symroom binary"\n'
            # Homebrew's `link_overwrite` DSL registers prefix-relative paths
            # (/opt/homebrew/Library/Homebrew/formula.rb:5392-5410); during
            # linking a conflicting file is backed up and the link retried when
            # Formula#link_overwrite? accepts it (formula_installer.rb:1398-1406).
            # The retired symbrain/symdesk formulae leave bin links behind.
            '  link_overwrite "bin/symbrain"\n'
            '  link_overwrite "bin/symdesk"\n\n'
            "  test do\n"
            '    assert_equal "symaira #{version}", shell_output("#{bin}/symaira version").lines.first.strip\n'
            '    assert_equal "symdesk #{version}", shell_output("#{bin}/symdesk version").lines.first.strip\n'
            '    assert_equal "symbrain #{version}", shell_output("#{bin}/symbrain version").lines.first.strip\n'
            '    assert_equal "symroom #{version}", shell_output("#{bin}/symroom version").lines.first.strip\n'
            "  end\n"
            "end\n")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="cmd", required=True)
    a = sub.add_parser("archive")
    a.add_argument("--version", required=True)
    a.add_argument("--os", required=True, choices=sorted({t[0] for t in TARGETS}))
    a.add_argument("--arch", required=True, choices=sorted({t[1] for t in TARGETS}))
    a.add_argument("--symaira", required=True, type=Path)
    a.add_argument("--symdesk", type=Path, help="accepted for build-script compatibility; not archived")
    a.add_argument("--out", required=True, type=Path)
    a.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[2])
    a.add_argument("--mtime", type=int, default=int(os.environ.get("SOURCE_DATE_EPOCH", "0")))
    v = sub.add_parser("verify")
    v.add_argument("--version", required=True)
    v.add_argument("--no-run", action="store_true", help="skip executing host-compatible binaries")
    v.add_argument("archives", nargs="+", type=Path)
    u = sub.add_parser("verify-set", help="check the complete unified release set in a directory")
    u.add_argument("--version", required=True)
    u.add_argument("directory", type=Path)
    c = sub.add_parser("checksums")
    c.add_argument("directory", type=Path)
    aa = sub.add_parser("add-app-checksums",
                        help="add the app ZIP and DMG of a directory to an existing checksums.txt")
    aa.add_argument("--version", required=True)
    aa.add_argument("--checksums", required=True, type=Path)
    aa.add_argument("directory", type=Path)
    va = sub.add_parser("verify-app-checksums",
                        help="check that checksums.txt covers the app ZIP and DMG of a directory")
    va.add_argument("--version", required=True)
    va.add_argument("--checksums", required=True, type=Path)
    va.add_argument("directory", type=Path)
    f = sub.add_parser("formula")
    f.add_argument("--version", required=True)
    f.add_argument("--checksums", required=True, type=Path)
    f.add_argument("--out", type=Path)
    t = sub.add_parser("target", help="print the Rust target triple for <os> <arch>")
    t.add_argument("os")
    t.add_argument("arch")
    args = parser.parse_args(argv)

    if args.cmd == "archive":
        path = build_archive(args.root, args.version, args.os, args.arch,
                             {"symaira": args.symaira}, args.out, args.mtime)
        print(path)
    elif args.cmd == "verify":
        errors = [e for p in args.archives for e in verify_archive(p, args.version, not args.no_run)]
        for error in errors:
            print(f"FAIL {error}", file=sys.stderr)
        if errors:
            return 1
        print(f"PASS {len(args.archives)} archive(s) match the release member contract")
    elif args.cmd == "verify-set":
        errors = verify_release_set(args.version, args.directory)
        for error in errors:
            print(f"FAIL {error}", file=sys.stderr)
        if errors:
            return 1
        print(f"PASS {len(unified_archive_names(args.version))} archives and one combined checksums.txt for {args.version}")
    elif args.cmd == "checksums":
        print(write_checksums(args.directory))
    elif args.cmd == "add-app-checksums":
        print(add_app_checksums(args.version, args.checksums, args.directory))
    elif args.cmd == "verify-app-checksums":
        errors = verify_app_checksums(args.version, args.checksums, args.directory)
        for error in errors:
            print(f"FAIL {error}", file=sys.stderr)
        if errors:
            return 1
        print(f"PASS checksums.txt covers {', '.join(app_asset_names(args.version))}")
    elif args.cmd == "formula":
        text = render_formula(args.version, args.checksums)
        if args.out:
            args.out.write_text(text)
        else:
            sys.stdout.write(text)
    elif args.cmd == "target":
        triple = TARGETS.get((args.os, args.arch))
        if not triple:
            print(f"unsupported target {args.os}/{args.arch}", file=sys.stderr)
            return 2
        print(triple)
    return 0


if __name__ == "__main__":
    sys.exit(main())
