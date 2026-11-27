"""Guard the central SYMDESK_*/SYMBRAIN_* alias allow-list.

Inventory 5a (Dev/evidence/symaira/umbau-2026-11/n3/rename-inventory.md) lists
the environment variables this product owns. Only the user-facing subset may
be renamed; the rest are test/oracle seams. Production reads of a user-facing
legacy name must go through env_alias, never raw std::env.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
DESK_ALIAS = ROOT / "crates/symdesk-core/src/env_alias.rs"
BRAIN_ALIAS = ROOT / "brain/rust/symbrain-core/src/env_alias.rs"

# Runtime config/secret names from inventory 5a plus the spec §6 examples.
EXPECTED_DESK = {
    "SYMDESK_ANTHROPIC_URL",
    "SYMDESK_LLM_API_KEY",
    "SYMDESK_LLM_MODEL",
    "SYMDESK_LLM_PROVIDER",
    "SYMDESK_MAX_TOKENS",
    "SYMDESK_MEMORY",
    "SYMDESK_OLLAMA_MODEL",
    "SYMDESK_OLLAMA_URL",
    "SYMDESK_SERVER_LISTEN",
    "SYMDESK_SERVER_TOKEN",
    "SYMDESK_SERVER_URL",
    "SYMDESK_SIDECAR",
    "SYMDESK_VAULT",
    "SYMDESK_WORKER_TOKEN",
}
EXPECTED_BRAIN = {
    "SYMBRAIN_AUDIT_ENABLED",
    "SYMBRAIN_DEFAULT_PROFILE",
    "SYMBRAIN_MEMORY_DB",
    "SYMBRAIN_MEMORY_DB_PATH",
    "SYMBRAIN_MEMORY_SYNC_RELAY_PASSPHRASE",
    "SYMBRAIN_MEMORY_SYNC_TOKEN",
    "SYMBRAIN_SERVERS_VAULT_BINARY_PATH",
    "SYMBRAIN_SKILLS_BASE_DIR",
}

RAW_ENV_READ = re.compile(
    r"(?:std::)?env::(?:var|var_os)\(\s*\"(SYM(?:DESK|BRAIN)_[A-Z0-9_]+)\""
)


def parse_const(path: Path, name: str) -> set[str]:
    text = path.read_text(encoding="utf-8")
    match = re.search(rf"const {name}: &\[&str\] = &\[(.*?)\];", text, re.S)
    if match is None:
        raise AssertionError(f"{name} missing in {path}")
    return set(re.findall(r'"([A-Z0-9_]+)"', match.group(1)))


def production_sources() -> list[Path]:
    files: list[Path] = []
    for base in (ROOT / "crates", ROOT / "brain/rust"):
        for crate in sorted(base.iterdir()):
            src = crate / "src"
            if not src.is_dir():
                continue
            files.extend(
                p
                for p in src.rglob("*.rs")
                if not p.name.endswith("_tests.rs") and "tests" not in p.parts
            )
    return files


class EnvAliasInventoryTests(unittest.TestCase):
    def test_allow_lists_cover_user_facing_names_and_exclude_test_seams(self) -> None:
        desk = parse_const(DESK_ALIAS, "USER_FACING")
        brain = parse_const(BRAIN_ALIAS, "USER_FACING")
        self.assertTrue(EXPECTED_DESK <= desk, f"missing desk names: {EXPECTED_DESK - desk}")
        self.assertTrue(
            EXPECTED_BRAIN <= brain, f"missing brain names: {EXPECTED_BRAIN - brain}"
        )
        self.assertFalse(desk & parse_const(DESK_ALIAS, "KEEP_OLD"))
        self.assertFalse(brain & parse_const(BRAIN_ALIAS, "KEEP_OLD"))
        self.assertNotIn("SYMDESK_PORT_INTERRUPT_READY", desk)
        self.assertNotIn("SYMBRAIN_GO_BINARY", brain)

    def test_production_has_no_raw_reads_of_aliased_names(self) -> None:
        aliases = parse_const(DESK_ALIAS, "USER_FACING") | parse_const(
            BRAIN_ALIAS, "USER_FACING"
        )
        violations: list[str] = []
        for path in production_sources():
            text = path.read_text(encoding="utf-8")
            # Inline #[cfg(test)] modules are tests, not production reads.
            text = text.split("#[cfg(test)]", 1)[0]
            for name in RAW_ENV_READ.findall(text):
                if name in aliases:
                    violations.append(f"{path.relative_to(ROOT)}: {name}")
        self.assertEqual(violations, [], "raw env reads bypass env_alias")


if __name__ == "__main__":
    unittest.main()
