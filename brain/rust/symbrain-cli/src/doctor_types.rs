pub(crate) const BUILTINS: [&str; 3] = ["memory", "skills", "usage"];
pub(crate) const OPTIONAL_MODULES: [(&str, &str); 3] = [
    ("browse", "symbrowse"),
    ("operate", "symoperate"),
    ("scope", "symscope"),
];

use serde::{Deserialize, Serialize};
use symbrain_audit::Degradation;

#[derive(Debug, Serialize)]
pub(crate) struct DirCheck {
    pub(crate) path: String,
    pub(crate) exists: bool,
}

#[derive(Debug, Serialize)]
pub(crate) struct ConfigCheck {
    pub(crate) path: String,
    pub(crate) exists: bool,
    pub(crate) parsed: bool,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub(crate) error: String,
}

#[derive(Debug, Serialize)]
pub(crate) struct ServerCheck {
    pub(crate) name: String,
    pub(crate) binary: String,
    pub(crate) found: bool,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub(crate) path: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub(crate) version: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub(crate) managed_version: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub(crate) origin: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub(crate) probe_error: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub(crate) install_hint: String,
}

#[derive(Debug, Serialize)]
pub(crate) struct ManagedCoreCheck {
    pub(crate) name: String,
    /// Binary file name, for human hints only; not part of the JSON shape.
    #[serde(skip)]
    pub(crate) binary: String,
    pub(crate) pinned: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub(crate) version: String,
    /// Installed binary reports a version other than the pinned one.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub(crate) mismatch: bool,
    /// The provenance sidecar records a binary hash other than the installed
    /// binary's, e.g. after an upgrade outside symbrain.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub(crate) provenance_stale: bool,
}

#[derive(Debug, Deserialize, Serialize)]
pub(crate) struct ManagedModuleProvenance {
    pub(crate) binary: String,
    pub(crate) source: String,
    pub(crate) version: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub(crate) repo: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub(crate) receiver_commit: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub(crate) module_dir: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub(crate) builder: String,
    pub(crate) built_at: String,
    pub(crate) binary_sha256: String,
}

/// A managed copy of a core that now ships with the product.
#[derive(Debug, Serialize)]
pub(crate) struct SupersededCoreCheck {
    pub(crate) name: String,
    /// The managed copy under `~/.symaira/bin`.
    pub(crate) path: String,
    /// False when no bundled or Homebrew copy exists, so this one is all there is.
    pub(crate) superseded: bool,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub(crate) winner: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub(crate) winner_origin: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub(crate) remove_command: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub(crate) install_hint: String,
    /// The provenance sidecar next to the copy records a different binary hash.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub(crate) provenance_stale: bool,
}

#[derive(Debug, Serialize)]
pub(crate) struct ManagedModuleCheck {
    pub(crate) module: String,
    pub(crate) binary: String,
    pub(crate) installed: bool,
    pub(crate) path: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) provenance: Option<ManagedModuleProvenance>,
    /// See [`ManagedCoreCheck::provenance_stale`].
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub(crate) provenance_stale: bool,
}

#[derive(Debug, Serialize)]
pub(crate) struct MemoryDbCheck {
    pub(crate) path: String,
    pub(crate) exists: bool,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub(crate) mode: String,
    pub(crate) mode_ok: bool,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub(crate) quick_check: String,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub(crate) legacy: bool,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub(crate) error: String,
}

#[derive(Debug, Serialize)]
pub(crate) struct SkillsLibraryCheck {
    pub(crate) path: String,
    pub(crate) exists: bool,
    pub(crate) count: usize,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub(crate) legacy: bool,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub(crate) error: String,
}

#[derive(Debug, Serialize)]
#[allow(clippy::struct_excessive_bools)] // Existing JSON schema exposes independent check facts.
pub(crate) struct HarnessCheck {
    pub(crate) name: String,
    pub(crate) config_path: String,
    pub(crate) config_found: bool,
    pub(crate) config_parsed: bool,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub(crate) config_error: String,
    pub(crate) supports_mcp_install: bool,
    pub(crate) installed: bool,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub(crate) profile: String,
    pub(crate) profile_exists: bool,
    pub(crate) profile_missing: bool,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub(crate) superseded: Vec<String>,
}

/// A first-run state backup that was paused before it finished (#1020).
#[derive(Debug, Serialize)]
pub(crate) struct PendingBackup {
    pub(crate) app: String,
    pub(crate) partial_path: String,
    /// A live process is copying right now.
    pub(crate) running: bool,
    /// How to let the backup finish.
    pub(crate) finish: String,
}

#[derive(Debug, Serialize)]
pub(crate) struct ProfileHandshake {
    pub(crate) profile: String,
    pub(crate) server: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub(crate) protocol_version: String,
    pub(crate) tool_count: usize,
    pub(crate) exposed: usize,
    pub(crate) hidden: usize,
    pub(crate) unknown: usize,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub(crate) error: String,
}

#[derive(Debug, Clone, Serialize)]
pub(crate) struct LinkCheck {
    pub(crate) name: String,
    pub(crate) status: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub(crate) detail: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub(crate) remedy: String,
}

#[derive(Debug, Serialize)]
pub(crate) struct ForeignAccessRisk {
    pub(crate) profile: String,
    pub(crate) server: String,
    pub(crate) detail: String,
}

#[derive(Debug, Serialize)]
pub(crate) struct DoctorReport {
    pub(crate) config_dir: DirCheck,
    pub(crate) data_dir: DirCheck,
    pub(crate) cache_dir: DirCheck,
    pub(crate) config: ConfigCheck,
    pub(crate) managed_dir: DirCheck,
    pub(crate) builtins: Vec<String>,
    pub(crate) servers: Vec<ServerCheck>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub(crate) managed_cores: Vec<ManagedCoreCheck>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub(crate) managed_modules: Vec<ManagedModuleCheck>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub(crate) superseded_cores: Vec<SupersededCoreCheck>,
    pub(crate) memory_db: MemoryDbCheck,
    pub(crate) skills_library: SkillsLibraryCheck,
    pub(crate) profiles: Vec<String>,
    pub(crate) harnesses: Vec<HarnessCheck>,
    /// `profiles/*/config.yaml` of Hermes; read-only (#1024).
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub(crate) hermes_profiles: Vec<HarnessCheck>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub(crate) pending_backups: Vec<PendingBackup>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub(crate) handshakes: Vec<ProfileHandshake>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub(crate) links: Vec<LinkCheck>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub(crate) foreign_access_risks: Vec<ForeignAccessRisk>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub(crate) degradations: Vec<Degradation>,
}

#[derive(Clone, Copy)]
pub(crate) struct HarnessSpec {
    pub(crate) name: &'static str,
    pub(crate) format: &'static str,
    pub(crate) servers_key: &'static str,
    pub(crate) supports_mcp_install: bool,
}

pub(crate) const HARNESSES: [HarnessSpec; 9] = [
    HarnessSpec {
        name: "claude",
        format: "json",
        servers_key: "mcpServers",
        supports_mcp_install: true,
    },
    HarnessSpec {
        name: "claude-desktop",
        format: "json",
        servers_key: "mcpServers",
        supports_mcp_install: true,
    },
    HarnessSpec {
        name: "cursor",
        format: "json",
        servers_key: "mcpServers",
        supports_mcp_install: true,
    },
    HarnessSpec {
        name: "opencode",
        format: "json",
        servers_key: "mcpServers",
        supports_mcp_install: true,
    },
    HarnessSpec {
        name: "codex",
        format: "toml",
        servers_key: "mcp_servers",
        supports_mcp_install: true,
    },
    HarnessSpec {
        name: "antigravity",
        format: "json",
        servers_key: "mcpServers",
        supports_mcp_install: true,
    },
    HarnessSpec {
        name: "agents",
        format: "unsupported",
        servers_key: "",
        supports_mcp_install: false,
    },
    HarnessSpec {
        name: "hermes",
        // Read-only detection: install/uninstall stay unsupported.
        format: "yaml",
        servers_key: "mcp_servers",
        supports_mcp_install: false,
    },
    HarnessSpec {
        name: "openclaw",
        format: "unsupported",
        servers_key: "",
        supports_mcp_install: false,
    },
];
