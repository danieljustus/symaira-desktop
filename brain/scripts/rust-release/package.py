#!/usr/bin/env python3
"""Build and verify the release archives of the Rust CLI.

  package.py archive --version V --os linux --arch amd64 \
      --rust target/release/symbrain --out dist
  package.py archive --version V --os linux --arch amd64 --product symbrowse \
      --rust browse/target/release/symbrowse --out dist
  package.py archive --version V --os darwin --arch arm64 \\
      --rust target/release/symbrain --out dist \\
      --extra-binary symbrowse=browse/target/release/symbrowse \\
      --extra-binary symoperate=.../symoperate --extra-binary symscope=.../symscope
  package.py checksums --dir dist
  package.py verify --version V --dir dist

Archive names and documentation members keep the GoReleaser layout of the Go
releases (`<product>_<version>_<os>_<arch>.tar.gz`, product `symbrain` or
`symbrowse`). Since the release bundle (product boundaries revision 8) the
`symbrain` archive also carries the built-in workers as top-level executables:
`symbrowse` everywhere, plus `symoperate` and `symscope` on darwin (Operate and
Scope are macOS-only). The standalone `symbrowse` archive stays unchanged for
this release and holds only its own binary. Every archive carries the
documentation (the repository-root AGENTS.md, LICENSE and README.md); there is
no Go fallback. `verify` requires the full matrix: every product on every
platform. Output is byte-for-byte reproducible for the same inputs and
SOURCE_DATE_EPOCH.
"""

from __future__ import annotations

import argparse
import gzip
import hashlib
import io
import os
import re
import sys
import tarfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DOCS = ["AGENTS.md", "LICENSE", "README.md"]
PLATFORMS = [("darwin", "arm64"), ("linux", "amd64"), ("linux", "arm64")]
PRODUCTS = ["symbrain", "symbrowse"]
# Worker executables bundled into the symbrain archive of each OS.
BUNDLED_WORKERS = {"darwin": ["symbrowse", "symoperate", "symscope"], "linux": ["symbrowse"]}
VERSION = re.compile(r"^[0-9A-Za-z.+-]+$")


def archive_name(version: str, goos: str, goarch: str, product: str = "symbrain") -> str:
    return f"{product}_{version}_{goos}_{goarch}.tar.gz"


def expected_members(product: str, goos: str) -> list[str]:
    """Every member name the archive of this product and OS must hold."""
    workers = BUNDLED_WORKERS[goos] if product == "symbrain" else []
    return sorted([*DOCS, product, *workers])


def members(rust: Path, product: str = "symbrain", extras: dict[str, Path] | None = None) -> list[tuple[str, bytes, int]]:
    entries = [(name, (ROOT / name).read_bytes(), 0o644) for name in DOCS]
    entries.append((product, rust.read_bytes(), 0o755))
    entries += [(name, path.read_bytes(), 0o755) for name, path in (extras or {}).items()]
    return sorted(entries)


def parse_extras(specs: list[str], product: str, goos: str) -> dict[str, Path]:
    """Validate repeated `--extra-binary NAME=PATH` arguments for one archive."""
    extras: dict[str, Path] = {}
    for spec in specs:
        name, sep, raw = spec.partition("=")
        if not sep or not raw:
            raise SystemExit(f"--extra-binary expects NAME=PATH, got {spec!r}")
        if product != "symbrain":
            raise SystemExit(f"--extra-binary is only valid for the symbrain archive, not {product}")
        if name not in BUNDLED_WORKERS[goos]:
            raise SystemExit(f"{name!r} is not a bundled worker of the {goos} symbrain archive "
                             f"(allowed: {', '.join(BUNDLED_WORKERS[goos])})")
        if name in extras:
            raise SystemExit(f"duplicate --extra-binary {name}")
        path = Path(raw)
        if not path.is_file() or path.stat().st_size == 0:
            raise SystemExit(f"--extra-binary {name}: {path} is not a non-empty file")
        extras[name] = path
    return extras


def write_archive(path: Path, entries: list[tuple[str, bytes, int]], epoch: int) -> None:
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w", format=tarfile.PAX_FORMAT) as archive:
        for name, data, mode in entries:
            info = tarfile.TarInfo(name)
            info.size, info.mode, info.mtime = len(data), mode, epoch
            info.uid = info.gid = 0
            info.uname = info.gname = ""
            archive.addfile(info, io.BytesIO(data))
    with open(path, "wb") as raw, gzip.GzipFile(filename="", mode="wb", fileobj=raw, mtime=0) as gz:
        gz.write(buffer.getvalue())


def write_checksums(directory: Path) -> Path:
    archives = sorted(p for p in directory.iterdir() if p.name.endswith(".tar.gz"))
    if not archives:
        raise SystemExit(f"no archives in {directory}")
    lines = [f"{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.name}\n" for p in archives]
    target = directory / "checksums.txt"
    target.write_text("".join(lines), encoding="ascii", newline="\n")
    return target


def verify(version: str, directory: Path, foreign_prefixes: tuple[str, ...] = ()) -> list[str]:
    """Return every release-contract violation of a complete bundle.

    The unified release holds the Desktop archives next to these six. Archives
    whose name starts with one of `foreign_prefixes` (`symaira-desktop_`) are
    not judged against the Brain contract (scripts/release/package.py verifies
    them) but must still be listed in checksums.txt with a matching digest.
    """
    problems = []
    expected = {
        archive_name(version, goos, goarch, product) for product in PRODUCTS for goos, goarch in PLATFORMS
    }
    everything = {p.name for p in directory.iterdir() if p.name.endswith(".tar.gz")}
    foreign = {name for name in everything if name.startswith(foreign_prefixes)} if foreign_prefixes else set()
    present = everything - foreign
    problems += [f"missing archive {name}" for name in sorted(expected - present)]
    problems += [f"unexpected archive {name}" for name in sorted(present - expected)]
    sums = directory / "checksums.txt"
    listed = {}
    if sums.is_file():
        for line in sums.read_text(encoding="ascii").splitlines():
            digest, _, name = line.partition("  ")
            listed[name] = digest
    else:
        problems.append("missing checksums.txt")
    if sums.is_file() and set(listed) != everything:
        problems.append(f"checksums.txt lists {sorted(listed)}, bundle has {sorted(everything)}")
    for name in sorted(foreign):
        if listed.get(name) != hashlib.sha256((directory / name).read_bytes()).hexdigest():
            problems.append(f"{name}: checksum mismatch")
    docs = {name: (ROOT / name).read_bytes() for name in DOCS}
    for name in sorted(expected & present):
        product = name.split("_", 1)[0]
        path = directory / name
        if listed.get(name) != hashlib.sha256(path.read_bytes()).hexdigest():
            problems.append(f"{name}: checksum mismatch")
        with tarfile.open(path) as archive:
            entries = {m.name: m for m in archive.getmembers()}
            goos = name.split("_")[2]
            if sorted(entries) != expected_members(product, goos):
                problems.append(f"{name}: members {sorted(entries)}")
                continue
            for member, info in entries.items():
                executable = member not in DOCS
                mode = 0o755 if executable else 0o644
                if not info.isfile() or info.mode != mode or (info.uid, info.gid) != (0, 0):
                    problems.append(f"{name}: {member} is not a root-owned {oct(mode)} file")
                data = archive.extractfile(info).read()
                if member in docs and data != docs[member]:
                    problems.append(f"{name}: {member} differs from the source tree")
                if executable and not data:
                    problems.append(f"{name}: empty {member} binary")
    return problems


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    build = commands.add_parser("archive")
    build.add_argument("--version", required=True)
    build.add_argument("--os", required=True, choices=sorted({p[0] for p in PLATFORMS}))
    build.add_argument("--arch", required=True, choices=sorted({p[1] for p in PLATFORMS}))
    build.add_argument("--product", default="symbrain", choices=PRODUCTS)
    build.add_argument("--rust", required=True, type=Path, help="path of the built product binary")
    build.add_argument("--extra-binary", action="append", default=[], metavar="NAME=PATH",
                       help="worker executable to bundle at the top level of the symbrain archive "
                            "(symbrowse; symoperate and symscope on darwin); repeatable")
    build.add_argument("--out", required=True, type=Path)
    sums = commands.add_parser("checksums")
    sums.add_argument("--dir", required=True, type=Path)
    check = commands.add_parser("verify")
    check.add_argument("--version", required=True)
    check.add_argument("--dir", required=True, type=Path)
    check.add_argument("--foreign-prefix", action="append", default=[], metavar="PREFIX",
                       help="archives with this name prefix (symaira-desktop_) belong to the other product "
                            "set of the unified release: only their checksums.txt entry is checked; repeatable")
    args = parser.parse_args(argv)

    if args.command == "checksums":
        print(write_checksums(args.dir))
        return 0
    if args.command == "verify":
        problems = verify(args.version, args.dir, tuple(args.foreign_prefix))
        for problem in problems:
            print(f"release contract: FAIL {problem}", file=sys.stderr)
        if problems:
            return 1
        print(f"release contract: PASS {len(PRODUCTS) * len(PLATFORMS)} archives for {args.version}")
        return 0
    if not VERSION.fullmatch(args.version) or args.version.startswith("v"):
        raise SystemExit(f"invalid version {args.version!r} (no leading v)")
    if (args.os, args.arch) not in PLATFORMS:
        raise SystemExit(f"unsupported release platform: {args.os}/{args.arch}")
    epoch = int(os.environ.get("SOURCE_DATE_EPOCH", "0"))
    args.out.mkdir(parents=True, exist_ok=True)
    path = args.out / archive_name(args.version, args.os, args.arch, args.product)
    extras = parse_extras(args.extra_binary, args.product, args.os)
    write_archive(path, members(args.rust, args.product, extras), epoch)
    print(path)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
