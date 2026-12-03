#!/usr/bin/env python3
"""One version source for every version site of the unified release.

One `v<version>` tag produces every artifact (Desktop and Brain), so every
place that spells the version must move together:

  set_version.py 0.17.0              rewrite every site
  set_version.py --check 0.17.0      fail unless every site already reads 0.17.0
  set_version.py --check --group brain 0.17.0   same, for the Brain (or desktop) sites only
  set_version.py --consistent --group brain     fail unless the group's sites agree with each other
  set_version.py --list              print the sites and what they read today
  set_version.py --root DIR ...      operate on a copy of the tree (dry runs)

Sites (see SITES): the Desktop and Brain `MARKETING_VERSION` entries in
project.yml and the tracked Xcode projects, the Home Assistant add-on config,
the README version lines, the root `[workspace.package]` version (only the
Brain crates inherit it) with the internal path-dependency pins of the Brain
crates, the literal in `brain/rust/symaira-cutover`, the exact `=x.y.z` pin in
symbrowse-cli, the pin in `brain/fuzz`, and the matching entries of the Brain
crates in the root `Cargo.lock` and the nested workspaces' locks. Desktop's own
crates stay at `0.0.0` (also in the shared root `Cargo.lock`) (binaries take their version from SYMDESK_VERSION/SYMBRAIN_VERSION/
SYMBROWSE_VERSION at build time), so no Desktop Cargo file is touched.

The tool is stdlib-only, rewrites a file only when its content changes and
refuses to run when a site pattern matches fewer places than expected.
"""
from __future__ import annotations

import argparse
import re
import sys
from dataclasses import dataclass
from pathlib import Path

SEMVER = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?$")
# Version values as they appear in the files (a leading `=` is an exact pin).
VALUE = r"[0-9][0-9A-Za-z.+-]*"


@dataclass(frozen=True)
class Site:
    path: str
    pattern: str  # regex with three groups: prefix, value, suffix
    count: int  # exact number of matches expected
    note: str
    flags: int = re.M

    def regex(self) -> re.Pattern[str]:
        return re.compile(self.pattern, self.flags)


def _site(path, pattern, count, note, flags=re.M):
    return Site(path, pattern, count, note, flags)


SITES: tuple[Site, ...] = (
    # --- Desktop ---------------------------------------------------------
    _site("project.yml", rf'(MARKETING_VERSION: ")({VALUE})(")', 4, "Desktop app targets (SymDesk, SymDeskMobile, extensions)"),
    _site("SymDesk.xcodeproj/project.pbxproj", rf"(MARKETING_VERSION = )({VALUE})(;)", 8, "tracked Desktop Xcode project"),
    _site("home-assistant-addon/symdesk/config.yaml", rf'(^version: ")({VALUE})(")', 1, "Home Assistant add-on"),
    _site("README.md", rf"(^VERSION=)({VALUE})($)", 1, "README install example"),
    _site("README.md", rf"(^IOS_VERSION=)({VALUE})( \\$)", 1, "README iOS build example"),
    _site("README.md", rf'("tool":"symdesk","version":")({VALUE})(")', 1, "README version JSON sample"),
    # --- Brain -----------------------------------------------------------
    _site("Cargo.toml", rf'(^\[workspace\.package\]\n(?:#[^\n]*\n)*version = ")({VALUE})(")', 1, "Brain [workspace.package] version (root workspace)"),
    _site("brain/rust/symaira-cutover/Cargo.toml", rf'(^\[package\]\nname = "symaira-cutover"\n(?:[a-z-]+ = [^\n]*\n)*?version = ")({VALUE})(")', 1, "symaira-cutover own literal"),
    _site("brain/browse/crates/symbrowse-cli/Cargo.toml", rf'(symaira-cutover = \{{ path = "[^"]+", version = "=)({VALUE})(" \}})', 1, "symbrowse-cli exact pin on symaira-cutover"),
    _site("brain/fuzz/Cargo.toml", rf'(^symbrain-mcp = \{{ version = ")({VALUE})(", path = "\.\./rust/symbrain-mcp" \}})', 1, "brain/fuzz pin"),
    _site("brain/README.md", rf"(\*\*Status:\*\* `v)({VALUE})(` released)", 1, "Brain README status line"),
    # The Browse hardening gate (`rust_hardening_inventory.py --check`) records
    # the path crate's version; a bump that skips it fails that gate on main.
    _site("brain/browse/security/rust-hardening-inventory.json",
          rf'("name": "symaira-cutover",\n\s+"source": "workspace",\n\s+"version": ")({VALUE})(")', 1,
          "Browse hardening inventory entry for symaira-cutover"),
)
# The 19 internal path-dependency pins of the Brain crates are matched by one
# rule instead of one literal per crate.
PIN_PATH = "Cargo.toml"
PIN_PATTERN = re.compile(rf'(^[a-z][a-z0-9-]* = \{{ version = ")({VALUE})(", path = "brain/rust/[a-z-]+" \}})', re.M)
# Brain's crates are members of the root workspace; the root lock holds them next
# to Desktop's crates (which keep 0.0.0). The nested workspaces keep their own.
ROOT_LOCK = "Cargo.lock"
LOCKS = (
    ROOT_LOCK,
    "brain/browse/Cargo.lock",
    "brain/fuzz/Cargo.lock",
    "brain/browse/fuzz/Cargo.lock",
    # Desktop's fuzz workspace pulls Brain's crates in through symdesk-protocol;
    # the v0.17.0 bump left them at 0.16.1 here.
    "fuzz/Cargo.lock",
)
BRAIN_CRATES_GLOB = "brain/rust/*/Cargo.toml"
LOCK_PACKAGE = re.compile(r'(\[\[package\]\]\nname = ")([^"]+)("\nversion = ")([^"]+)(")(\n(?:(?!\[\[package\]\])[^\n]*\n?)*)')


def workspace_crates(root: Path) -> set[str]:
    """Package names of Brain's own crates (the path crates in the locks)."""
    names = set()
    for manifest_path in sorted(root.glob(BRAIN_CRATES_GLOB)):
        manifest = manifest_path.read_text(encoding="utf-8")
        name = re.search(r'^\[package\]\nname = "([^"]+)"', manifest, re.M)
        if not name:
            raise SystemExit(f"{manifest_path.relative_to(root)}: no [package] name")
        names.add(name.group(1))
    if not names:
        raise SystemExit(f"{BRAIN_CRATES_GLOB}: no Brain crates found")
    return names


def read(root: Path, rel: str) -> str:
    return (root / rel).read_text(encoding="utf-8")


def rewrite(text: str, pattern: re.Pattern[str], version: str) -> tuple[str, list[str]]:
    seen: list[str] = []

    def sub(match: re.Match[str]) -> str:
        seen.append(match.group(2))
        return match.group(1) + version + match.group(3)

    return pattern.sub(sub, text), seen


def _lock_sub(names: set[str], version: str, seen: list[str]):
    def sub(match: re.Match[str]) -> str:
        head, name, mid, current, quote, body = match.groups()
        # Path crates have no `source`; registry/git packages keep their version.
        if name in names and "\nsource = " not in "\n" + body:
            seen.append(current)
            return head + name + mid + version + quote + body
        return match.group(0)

    return sub


def apply(root: Path, version: str, write: bool) -> dict[str, list[str]]:
    """Rewrite (or only inspect) every site; return the values found before the rewrite, per site."""
    problems: list[str] = []
    found: dict[str, list[str]] = {}
    pending: dict[str, str] = {}

    def text_of(rel: str) -> str:
        return pending[rel] if rel in pending else read(root, rel)

    for site in SITES:
        new, seen = rewrite(text_of(site.path), site.regex(), version)
        found.setdefault(f"{site.path} :: {site.note}", []).extend(seen)
        if len(seen) != site.count:
            problems.append(f"{site.path}: {site.note}: expected {site.count} match(es), found {len(seen)}")
        pending[site.path] = new

    new, seen = rewrite(text_of(PIN_PATH), PIN_PATTERN, version)
    found[f"{PIN_PATH} :: internal path-dependency pins"] = seen
    if len(seen) != 19:
        problems.append(f"{PIN_PATH}: expected 19 internal path-dependency pins, found {len(seen)}")
    pending[PIN_PATH] = new

    names = workspace_crates(root)
    for lock in LOCKS:
        if not (root / lock).is_file():
            problems.append(f"{lock}: missing")
            continue
        seen = []
        pending[lock] = LOCK_PACKAGE.sub(_lock_sub(names, version, seen), text_of(lock))
        found[f"{lock} :: workspace crate entries"] = seen
    # Locks must carry the same number of entries as the manifest declares: the
    # root lock holds every workspace crate, the others only those they depend on.
    if len(found[f"{ROOT_LOCK} :: workspace crate entries"]) != len(names):
        problems.append(f"{ROOT_LOCK}: expected {len(names)} workspace crate entries, found "
                        f"{len(found[f'{ROOT_LOCK} :: workspace crate entries'])}")

    if problems:
        raise SystemExit("set_version: " + "; ".join(problems))
    if write:
        for rel, text in pending.items():
            if text != read(root, rel):
                (root / rel).write_text(text, encoding="utf-8")
    return found


def group_of(label: str) -> str:
    # The root Cargo.toml/Cargo.lock sites are the Brain crates' version, not Desktop's.
    brain_sites = ("brain/", "Cargo.toml ::", "Cargo.lock ::", "fuzz/Cargo.lock ::")
    return "brain" if label.startswith(brain_sites) else "desktop"


def stale_sites(root: Path, version: str, group: str = "all") -> list[str]:
    """Sites whose current value differs from `version`."""
    return [f"{label}: reads {', '.join(sorted(set(values)))}, want {version}"
            for label, values in apply(root, version, write=False).items()
            if group in ("all", group_of(label)) and any(value != version for value in values)]


def inconsistent_sites(root: Path, group: str) -> list[str]:
    """The group's sites must all read one value (it may differ from the other group)."""
    found = {label: values for label, values in apply(root, "0.0.0", write=False).items()
             if group in ("all", group_of(label)) and values}
    readings = {value for values in found.values() for value in values}
    if len(readings) <= 1:
        return []
    return [f"{label}: reads {', '.join(sorted(set(values)))}" for label, values in found.items()] + \
           [f"{group} sites disagree: {', '.join(sorted(readings))}"]


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("version", nargs="?", help="SemVer without the leading v")
    parser.add_argument("--check", action="store_true", help="fail unless every site already reads VERSION")
    parser.add_argument("--consistent", action="store_true", help="fail unless the sites of --group agree with each other")
    parser.add_argument("--group", choices=("all", "desktop", "brain"), default="all", help="sites to check (default all)")
    parser.add_argument("--list", action="store_true", help="print every site with its current value")
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[2])
    args = parser.parse_args(argv)
    root = args.root.resolve()

    if args.list:
        for label, values in apply(root, "0.0.0", write=False).items():
            print(f"{label}: {', '.join(sorted(set(values))) or '-'}")
        return 0
    if args.consistent:
        bad = inconsistent_sites(root, args.group)
        for line in bad:
            print(f"FAIL {line}", file=sys.stderr)
        if not bad:
            print(f"PASS the {args.group} version sites agree")
        return 1 if bad else 0
    if not args.version or not SEMVER.fullmatch(args.version):
        parser.error("a SemVer version without the leading v is required (e.g. 0.17.0)")
    if args.check:
        bad = stale_sites(root, args.version, args.group)
        for line in bad:
            print(f"FAIL {line}", file=sys.stderr)
        if bad:
            print(f"run: python3 scripts/release/set_version.py {args.version}", file=sys.stderr)
            return 1
        print(f"PASS every {args.group} version site reads {args.version}")
        return 0
    for label, values in apply(root, args.version, write=True).items():
        print(f"set {label}: {', '.join(sorted(set(values))) or '-'} -> {args.version}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
