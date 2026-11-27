//! Native `mcp`/`serve` command wiring for the Rust gateway.
//!
//! Only backends with a real native implementation are connected here. Skills
//! remain fail-closed until their native handlers are available; Memory and
//! Activity are served by the embedded gateway store.

use std::collections::BTreeMap;
use std::ffi::OsString;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;
use std::time::Duration;

use symbrain_audit::{Config as AuditConfig, Logger};
use symbrain_broker::{Config as BrokerConfig, ManagedServer};
use symbrain_core::exit;
use symbrain_gateway::{Gateway, GatewayBackend};
use symbrain_policy::{
    Profile, SERVER_DESK, SERVER_OPERATE, SERVER_SCOPE, ServerConfig, ServerOptions,
    VAULT_MODE_OFF, load, load_file,
};
use toml_edit::{DocumentMut, Item, Value};

mod audit_config;
mod mcp_desk;

const VAULT_BINARY: &str = "symvault";
const VAULT_BINARY_ENV: &str = "SYMBRAIN_SERVERS_VAULT_BINARY_PATH";
const OPERATE_BINARY: &str = "symoperate";
const OPERATE_BINARY_ENV: &str = "SYMBRAIN_SERVERS_OPERATE_BINARY_PATH";
const SCOPE_BINARY: &str = "symscope";
const SCOPE_BINARY_ENV: &str = "SYMBRAIN_SERVERS_SCOPE_BINARY_PATH";
const DESK_BINARY: &str = "symdesk";
const DESK_BINARY_ENV: &str = "SYMBRAIN_SERVERS_DESK_BINARY_PATH";
const MCP_USAGE: &str = "Usage of mcp:\n  -profile string\n    \tprofile name to serve (required unless --profile-file is given)\n  -profile-file string\n    \tload the profile from this TOML file instead of the profiles directory\n  -vault-agent string\n    \tvault agent name for --stdio mode (default: harness-detected or 'claude-code')\n";

#[derive(Debug, Default)]
struct McpArgs {
    profile: Option<String>,
    profile_file: Option<PathBuf>,
    vault_agent: Option<String>,
}

/// Runs the native MCP gateway over the process stdio streams.
///
/// # Errors
/// Returns a process-style exit code. Configuration and profile failures use
/// exit code 2; protocol failures use exit code 1.
pub(crate) fn run(args: &[OsString], stderr: &mut dyn Write) -> u8 {
    let parsed = match parse_args(args, stderr) {
        Ok(parsed) => parsed,
        Err(code) => return code,
    };

    // Install cancellation before profile loading or backend construction so
    // SIGTERM cannot arrive while a managed child is becoming observable.
    let cancelled = match install_signal_flag() {
        Ok(flag) => flag,
        Err(error) => {
            let _ = writeln!(stderr, "symbrain mcp: install signal handlers: {error}");
            return exit::GENERIC;
        }
    };
    if cancelled.load(Ordering::Acquire) {
        return exit::OK;
    }

    let profile = match resolve_profile(&parsed) {
        Ok(profile) => profile,
        Err(error) => {
            let _ = writeln!(stderr, "symbrain mcp: {error}");
            return exit::NO_INPUT;
        }
    };
    if !check_embedded_handlers(&profile, stderr) {
        return exit::NO_INPUT;
    }
    for warning in mcp_desk::desk_warnings(&profile) {
        let _ = writeln!(stderr, "symbrain mcp: {warning}");
    }

    let global_audit_enabled = match audit_config::load_global_audit_enabled() {
        Ok(enabled) => enabled,
        Err(error) => {
            let _ = writeln!(stderr, "symbrain mcp: {error}");
            return exit::NO_INPUT;
        }
    };
    let audit_enabled = profile.audit.enabled && global_audit_enabled;

    let mut managed = Vec::new();
    let mut backends: BTreeMap<String, Arc<dyn GatewayBackend>> = BTreeMap::new();
    build_backends(
        &profile,
        parsed.vault_agent.as_deref(),
        stderr,
        &mut managed,
        &mut backends,
    );

    // Startup state is opt-in (#834): audit needs both the profile and the
    // resolved global setting, and is validated before any child starts.
    let audit = if audit_enabled {
        open_audit(&profile, stderr)
    } else {
        None
    };

    let gateway = match Gateway::with_memory_db(
        profile,
        backends,
        option_env!("SYMBRAIN_VERSION").unwrap_or("dev"),
        Some(crate::memory_cli::resolve_db_path(None)),
    )
    .map(|gateway| gateway.with_audit(audit))
    {
        Ok(gateway) => gateway,
        Err(error) => {
            shutdown_all(&managed);
            let _ = writeln!(stderr, "symbrain mcp: build gateway: {error}");
            return exit::NO_INPUT;
        }
    };

    if cancelled.load(Ordering::Acquire) {
        shutdown_all(&managed);
        return exit::OK;
    }

    // Keep the blocking stdin read off the signal-monitoring thread. On Unix,
    // a signal can arrive while the MCP peer has the pipe open and is not
    // sending a frame; the monitor still shuts down every child process group.
    let worker_cancelled = Arc::clone(&cancelled);
    let worker = thread::spawn(move || {
        let stdin = io::stdin();
        let mut stdout = io::stdout();
        symbrain_mcp::Server::new(&gateway).serve_io_with_cancel(
            worker_cancelled.as_ref(),
            stdin.lock(),
            &mut stdout,
        )
    });

    loop {
        if worker.is_finished() {
            return finish_worker(worker, &managed, &cancelled, stderr);
        }
        if cancelled.load(Ordering::Acquire) {
            shutdown_all(&managed);
            // The worker may still be blocked in stdin. It owns only process
            // stdio and will be torn down with this CLI process; child groups
            // have already been terminated above.
            return exit::OK;
        }
        thread::sleep(Duration::from_millis(10));
    }
}

fn open_audit(profile: &Profile, stderr: &mut dyn Write) -> Option<Arc<Logger>> {
    match Logger::open_preserving_unverified(
        &profile.name,
        AuditConfig {
            enabled: true,
            verbose: profile.audit.verbose,
        },
    ) {
        Ok((logger, preserved)) => {
            if let Some(preserved) = preserved {
                let reason = format!(
                    "previous audit log failed chain verification; preserved as {} and started a new chain",
                    preserved.display()
                );
                let _ = writeln!(stderr, "symbrain mcp: {reason}");
                logger.log_degradation("audit", &reason, "warning");
            }
            Some(Arc::new(logger))
        }
        Err(error) => {
            let _ = writeln!(stderr, "symbrain mcp: failed to open audit log: {error}");
            None
        }
    }
}

fn finish_worker(
    worker: thread::JoinHandle<Result<(), symbrain_mcp::ServerError>>,
    managed: &[Arc<ManagedServer>],
    cancelled: &AtomicBool,
    stderr: &mut dyn Write,
) -> u8 {
    let result = worker.join();
    shutdown_all(managed);
    match result {
        Ok(Ok(())) => exit::OK,
        Ok(Err(symbrain_mcp::ServerError::Cancelled)) if cancelled.load(Ordering::Acquire) => {
            exit::OK
        }
        Ok(Err(error)) => {
            let _ = writeln!(stderr, "symbrain mcp: {error}");
            exit::GENERIC
        }
        Err(_) => {
            let _ = writeln!(stderr, "symbrain mcp: gateway worker panicked");
            exit::GENERIC
        }
    }
}

/// Runs the deprecated `serve` spelling without changing the MCP transport.
pub(crate) fn run_serve(args: &[OsString], stderr: &mut dyn Write) -> u8 {
    let _ = writeln!(
        stderr,
        "symbrain: 'serve' is deprecated; use 'symbrain mcp' instead (serve will be removed in a future release)"
    );
    run(args, stderr)
}

fn parse_args(args: &[OsString], stderr: &mut dyn Write) -> Result<McpArgs, u8> {
    let args = crate::normalize_flags(args);
    let mut parsed = McpArgs::default();
    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        let text = arg.to_string_lossy();
        if text == "--" {
            if let Some(unexpected) = args.get(i + 1) {
                let _ = writeln!(
                    stderr,
                    "symbrain mcp: unexpected argument {:?}",
                    unexpected.to_string_lossy()
                );
                return Err(exit::NO_INPUT);
            }
            break;
        }
        if let Some(value) = inline_value(&text, "profile") {
            parsed.profile = Some(value);
        } else if let Some(value) = inline_value(&text, "profile-file") {
            parsed.profile_file = Some(PathBuf::from(value));
        } else if let Some(value) = inline_value(&text, "vault-agent") {
            parsed.vault_agent = Some(value);
        } else if matches!(text.as_ref(), "-profile" | "--profile") {
            let Some(value) = args.get(i + 1) else {
                return missing_value(stderr, "profile");
            };
            parsed.profile = Some(value.to_string_lossy().into_owned());
            i += 1;
        } else if matches!(text.as_ref(), "-profile-file" | "--profile-file") {
            let Some(value) = args.get(i + 1) else {
                return missing_value(stderr, "profile-file");
            };
            parsed.profile_file = Some(PathBuf::from(value));
            i += 1;
        } else if matches!(text.as_ref(), "-vault-agent" | "--vault-agent") {
            let Some(value) = args.get(i + 1) else {
                return missing_value(stderr, "vault-agent");
            };
            parsed.vault_agent = Some(value.to_string_lossy().into_owned());
            i += 1;
        } else if matches!(text.as_ref(), "-h" | "-help" | "--help") {
            let _ = write!(stderr, "{MCP_USAGE}");
            return Err(exit::NO_INPUT);
        } else if text.starts_with('-') {
            let _ = writeln!(
                stderr,
                "flag provided but not defined: -{}",
                text.trim_start_matches('-')
            );
            let _ = write!(stderr, "{MCP_USAGE}");
            return Err(exit::NO_INPUT);
        } else {
            let _ = writeln!(stderr, "symbrain mcp: unexpected argument {text:?}");
            return Err(exit::NO_INPUT);
        }
        i += 1;
    }
    if parsed.profile.is_none() && parsed.profile_file.is_none() {
        let _ = writeln!(
            stderr,
            "symbrain mcp: --profile is required (or --profile-file <path>)"
        );
        return Err(exit::NO_INPUT);
    }
    if parsed.profile.is_some() && parsed.profile_file.is_some() {
        let _ = writeln!(
            stderr,
            "symbrain mcp: --profile and --profile-file are mutually exclusive"
        );
        return Err(exit::NO_INPUT);
    }
    Ok(parsed)
}

fn inline_value(arg: &str, name: &str) -> Option<String> {
    arg.strip_prefix(&format!("-{name}="))
        .or_else(|| arg.strip_prefix(&format!("--{name}=")))
        .map(ToOwned::to_owned)
}

fn missing_value(stderr: &mut dyn Write, name: &str) -> Result<McpArgs, u8> {
    let _ = writeln!(stderr, "flag needs an argument: -{name}");
    let _ = write!(stderr, "{MCP_USAGE}");
    Err(exit::NO_INPUT)
}

fn resolve_profile(args: &McpArgs) -> Result<Profile, symbrain_policy::ProfileError> {
    if let Some(path) = &args.profile_file {
        load_file(path)
    } else {
        load(args.profile.as_deref().unwrap_or_default())
    }
}

fn check_embedded_handlers(_profile: &Profile, _stderr: &mut dyn Write) -> bool {
    true
}

/// Vault agent used when `--vault-agent` is absent, as the usage text documents.
pub(crate) const DEFAULT_VAULT_AGENT: &str = "claude-code";

/// The vault child argv shared by the gateway and doctor's handshake probe.
///
/// symvault only accepts `--allow-locked` in stdio mode, and stdio mode needs
/// an agent; without both a plain `serve` starts the HTTP server (#1018).
pub(crate) fn vault_child_args(agent: &str) -> Vec<String> {
    ["serve", "--stdio", "--agent", agent, "--allow-locked"]
        .map(str::to_string)
        .to_vec()
}

fn build_backends(
    profile: &Profile,
    vault_agent: Option<&str>,
    stderr: &mut dyn Write,
    managed: &mut Vec<Arc<ManagedServer>>,
    backends: &mut BTreeMap<String, Arc<dyn GatewayBackend>>,
) {
    let vault = profile.server("vault");
    if vault.enabled && vault.mode != VAULT_MODE_OFF {
        let override_path = symbrain_core::env_alias::var(VAULT_BINARY_ENV)
            .ok()
            .filter(|value| !value.is_empty())
            .or_else(configured_vault_path);
        match symbrain_broker::discover(VAULT_BINARY, override_path.as_deref().unwrap_or_default())
        {
            Ok(path) => {
                let args = vault_child_args(vault_agent.unwrap_or(DEFAULT_VAULT_AGENT));
                let timeout = mcp_desk::call_timeout("vault", &profile.server_options("vault"));
                insert_managed("vault", path, args, timeout, managed, backends);
            }
            Err(error) => {
                let _ = writeln!(stderr, "symbrain mcp: vault: {error}");
            }
        }
    }

    for alias in profile.server_aliases() {
        let config = profile.server(&alias);
        // The workers that ship beside symbrain are gateway backends of their
        // own aliases: a profile that enables the alias starts the worker, one
        // that does not starts nothing. The policy still decides which of the
        // worker's tools are exposed (operate/scope are default-deny).
        if let Some(worker) = BUNDLED_WORKERS.iter().find(|worker| worker.alias == alias) {
            if config.enabled {
                start_worker(worker, profile, stderr, managed, backends);
            }
            continue;
        }
        if symbrain_policy::is_core_alias(&alias) || !config.enabled {
            continue;
        }
        if !config.url.is_empty() && config.command.is_empty() {
            let _ = writeln!(
                stderr,
                "symbrain mcp: {alias}: url-only foreign server (no stdio transport yet); skipping"
            );
            continue;
        }
        if config.command.is_empty() {
            continue;
        }
        let command_path = Path::new(&config.command);
        let (binary_name, override_path) = if command_path.components().count() > 1 {
            (
                command_path
                    .file_name()
                    .and_then(|name| name.to_str())
                    .unwrap_or(&config.command),
                config.command.as_str(),
            )
        } else {
            (config.command.as_str(), "")
        };
        let timeout = mcp_desk::call_timeout(&alias, &profile.server_options(&alias));
        match symbrain_broker::discover(binary_name, override_path) {
            Ok(path) => insert_managed(
                &alias,
                path,
                config.args.clone(),
                timeout,
                managed,
                backends,
            ),
            Err(error) => {
                let _ = writeln!(stderr, "symbrain mcp: {alias}: {error}");
            }
        }
    }
}

/// A built-in worker served as the stdio backend of one profile alias.
struct BundledWorker {
    alias: &'static str,
    binary: &'static str,
    /// Environment override for the binary path; wins over `servers.<alias>.binary_path`.
    binary_env: &'static str,
    /// The worker's argv after its binary, derived from the alias configuration
    /// (`serve` for operate and scope; `mcp`, plus `--vault` and `--allow-write`
    /// as configured, for desk).
    args: fn(&ServerConfig, &ServerOptions) -> Vec<String>,
}

fn serve_args(_config: &ServerConfig, _options: &ServerOptions) -> Vec<String> {
    vec!["serve".to_string()]
}

const BUNDLED_WORKERS: [BundledWorker; 3] = [
    BundledWorker {
        alias: SERVER_OPERATE,
        binary: OPERATE_BINARY,
        binary_env: OPERATE_BINARY_ENV,
        args: serve_args,
    },
    BundledWorker {
        alias: SERVER_SCOPE,
        binary: SCOPE_BINARY,
        binary_env: SCOPE_BINARY_ENV,
        args: serve_args,
    },
    BundledWorker {
        alias: SERVER_DESK,
        binary: DESK_BINARY,
        binary_env: DESK_BINARY_ENV,
        args: mcp_desk::worker_args,
    },
];

/// Resolves the worker (override, next to the executable, managed directory,
/// `PATH`) and registers it as a backend. A worker that cannot be found is
/// reported once on stderr and left out, like any other missing backend.
fn start_worker(
    worker: &BundledWorker,
    profile: &Profile,
    stderr: &mut dyn Write,
    managed: &mut Vec<Arc<ManagedServer>>,
    backends: &mut BTreeMap<String, Arc<dyn GatewayBackend>>,
) {
    let override_path = symbrain_core::env_alias::var(worker.binary_env)
        .ok()
        .filter(|value| !value.is_empty())
        .or_else(|| configured_module_path(worker.alias));
    match symbrain_broker::discover(worker.binary, override_path.as_deref().unwrap_or_default()) {
        Ok(path) => {
            let config = profile.server(worker.alias);
            let options = profile.server_options(worker.alias);
            let args = (worker.args)(&config, &options);
            let timeout = mcp_desk::call_timeout(worker.alias, &options);
            insert_managed(worker.alias, path, args, timeout, managed, backends);
        }
        Err(error) => {
            let _ = writeln!(stderr, "symbrain mcp: {}: {error}", worker.alias);
        }
    }
}

fn insert_managed(
    alias: &str,
    path: String,
    args: Vec<String>,
    call_timeout: Duration,
    managed: &mut Vec<Arc<ManagedServer>>,
    backends: &mut BTreeMap<String, Arc<dyn GatewayBackend>>,
) {
    let server = Arc::new(ManagedServer::new(BrokerConfig {
        name: alias.to_string(),
        binary_path: path,
        args,
        init_timeout: Duration::from_secs(10),
        call_timeout,
        max_restarts: 3,
        backoff_base: Duration::from_secs(1),
        shutdown_timeout: Duration::from_secs(5),
        env: None,
        capture_stderr: false,
    }));
    backends.insert(
        alias.to_string(),
        Arc::clone(&server) as Arc<dyn GatewayBackend>,
    );
    managed.push(server);
}

fn shutdown_all(servers: &[Arc<ManagedServer>]) {
    for server in servers {
        server.shutdown();
    }
}

fn configured_vault_path() -> Option<String> {
    let contents = std::fs::read_to_string(symbrain_core::xdg::config_path()).ok()?;
    let document: DocumentMut = contents.parse().ok()?;
    let servers = document.get("servers")?.as_table_like()?;
    let vault = servers.get("vault")?.as_table_like()?;
    match vault.get("binary_path")? {
        Item::Value(Value::String(value)) if !value.value().is_empty() => {
            Some(value.value().clone())
        }
        _ => None,
    }
}

fn configured_module_path(alias: &str) -> Option<String> {
    let contents = std::fs::read_to_string(symbrain_core::xdg::config_path()).ok()?;
    let document: DocumentMut = contents.parse().ok()?;
    configured_module_path_from(&document, alias)
}

fn configured_module_path_from(document: &DocumentMut, alias: &str) -> Option<String> {
    let servers = document.get("servers")?.as_table_like()?;
    let server = servers.get(alias)?.as_table_like()?;
    match server.get("binary_path")? {
        Item::Value(Value::String(value)) if !value.value().is_empty() => {
            Some(value.value().clone())
        }
        _ => None,
    }
}

fn install_signal_flag() -> io::Result<Arc<AtomicBool>> {
    let cancelled = Arc::new(AtomicBool::new(false));
    signal_hook::flag::register(signal_hook::consts::SIGINT, Arc::clone(&cancelled))?;
    signal_hook::flag::register(signal_hook::consts::SIGTERM, Arc::clone(&cancelled))?;
    Ok(cancelled)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn inline_flags_accept_both_dash_forms() {
        assert_eq!(
            inline_value("-profile=one", "profile"),
            Some("one".to_string())
        );
        assert_eq!(
            inline_value("--profile=one", "profile"),
            Some("one".to_string())
        );
        assert_eq!(
            inline_value("-profile-file=room.toml", "profile-file"),
            Some("room.toml".to_string())
        );
    }

    #[test]
    fn configured_module_path_reads_server_override() {
        let document: DocumentMut = "[servers.operate]\nbinary_path = \"/opt/symoperate\"\n"
            .parse()
            .expect("valid config");
        assert_eq!(
            configured_module_path_from(&document, SERVER_OPERATE),
            Some("/opt/symoperate".to_string())
        );
        let empty: DocumentMut = "[servers.operate]\nbinary_path = \"\"\n"
            .parse()
            .expect("valid config");
        assert_eq!(configured_module_path_from(&empty, SERVER_OPERATE), None);
    }

    #[test]
    fn url_only_foreign_server_matches_go_warning_and_is_skipped() {
        let profile = symbrain_policy::profile::parse::parse(
            "url-only",
            r#"
[profile]
name = "url-only"

[servers.remote]
enabled = true
url = "https://mcp.example.com"
"#,
        )
        .expect("valid profile");
        let mut stderr = Vec::new();
        let mut managed = Vec::new();
        let mut backends = BTreeMap::new();

        build_backends(&profile, None, &mut stderr, &mut managed, &mut backends);

        assert_eq!(
            String::from_utf8(stderr).expect("UTF-8 warning"),
            "symbrain mcp: remote: url-only foreign server (no stdio transport yet); skipping\n"
        );
        assert!(managed.is_empty());
        assert!(backends.is_empty());
    }
}
