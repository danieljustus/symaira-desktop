//! `import_paperless`: the retired `symingest mcp` tool of the same name
//! (desktop#1400, docs/mcp-ingest-migration.md). A declared addition with an
//! inline definition (`assets/tools-additions.json`); the work is the one of
//! `symdesk paperless migrate`: same pipeline (`paperless_cli::migrate_pipeline`),
//! same importer (`symdesk_ingest::paperless_run::run`).
//!
//! The credential and the endpoint never come from the call. A tool whose
//! arguments chose both would let an agent send any secret the server can resolve
//! to a host of its choosing, so:
//!
//! * the instance URL is the configured one (`SYMINGEST_PAPERLESS_BASE_URL`, the
//!   symingest config files, or `PAPERLESS_URL`); a `base_url` argument is only
//!   accepted when it names that same instance;
//! * the API token is a secret reference (`env://`, `symvault://`, `keychain://`)
//!   named by the server environment (`SYMDESK_PAPERLESS_TOKEN_REF`, default
//!   `env://PAPERLESS_TOKEN`) and resolved by the shared secret-reference resolver;
//!   a `token` argument is refused and never echoed;
//! * the vault, archive and document store are the server's configuration, like
//!   every other ingest tool (no `vault_path`, `archive_path`, `db_path` or
//!   `report_path` override).
//!
//! Neither the token nor any resolved value is logged or put in an error, and the
//! importer's progress output is dropped: stdout carries only JSON-RPC frames;
//! diagnostics go to stderr (M1, docs/mcp-ingest-migration.md).
use std::{
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    thread,
    time::{Duration, Instant, SystemTime},
};

use serde_json::{Value, json};
use symdesk_ingest::{
    paperless_run::{
        CANCELED, Options, RunOutcome, Sink, mcp_ocr_budget, run, sweep_import_residue,
    },
    secretref,
};

use super::{
    ServerConfig,
    args::{Kind, decode, field},
    read::encoded,
};
use crate::{
    ingest_common::{configured_vault, resolve},
    paperless_cli::{MigrateLocations, migrate_pipeline},
};

pub(super) const NAME: &str = "import_paperless";

/// Overall bound of one call when `deadline_seconds` is not given: an hour. A
/// larger import stops at the deadline with a partial report; a rerun resumes it.
const DEFAULT_DEADLINE_SECONDS: i64 = 3600;
/// Largest `deadline_seconds` a call may ask for (six hours).
const MAX_DEADLINE_SECONDS: i64 = 21_600;
/// Most document ids one call may name: each one is a separate request.
const MAX_IDS: usize = 1000;

/// Server environment variable naming the secret reference of the API token.
const TOKEN_REFERENCE_VARIABLE: &str = "SYMDESK_PAPERLESS_TOKEN_REF";
const DEFAULT_TOKEN_REFERENCE: &str = "env://PAPERLESS_TOKEN";

/// Arguments that would move the credential, the endpoint or a write location
/// into the call. Refused, whatever their value.
const REFUSED: [(&str, &str); 5] = [
    (
        "token",
        "token is not accepted as an argument: name a secret reference in the server environment (SYMDESK_PAPERLESS_TOKEN_REF, e.g. symvault://paperless or env://PAPERLESS_TOKEN)",
    ),
    (
        "vault_path",
        "vault_path is not supported: the import writes to the vault of the server (--vault or the configuration)",
    ),
    (
        "archive_path",
        "archive_path is not supported: the archive is the one of the server configuration",
    ),
    (
        "db_path",
        "db_path is not supported: the document store is the one of the server configuration",
    ),
    (
        "report_path",
        "report_path is not supported: use symdesk paperless migrate for a migration report",
    ),
];

fn silent() -> Sink {
    Arc::new(|_| {})
}

fn trim_url(url: &str) -> &str {
    url.trim().trim_end_matches('/')
}

/// `YYYY-MM-DD`, a real calendar day.
fn valid_since(text: &str) -> bool {
    let mut parts = text.splitn(3, '-');
    let (Some(year), Some(month), Some(day)) = (parts.next(), parts.next(), parts.next()) else {
        return false;
    };
    if year.len() != 4 || month.len() != 2 || day.len() != 2 {
        return false;
    }
    let number = |part: &str| {
        part.bytes()
            .all(|byte| byte.is_ascii_digit())
            .then(|| part.parse::<i32>().ok())
            .flatten()
    };
    let (Some(year), Some(month), Some(day)) = (number(year), number(month), number(day)) else {
        return false;
    };
    u8::try_from(month)
        .ok()
        .and_then(|month| time::Month::try_from(month).ok())
        .zip(u8::try_from(day).ok())
        .is_some_and(|(month, day)| time::Date::from_calendar_date(year, month, day).is_ok())
}

/// `ids`: an array of positive integers or a comma/space separated string, at
/// most `MAX_IDS` of them.
fn document_ids(value: Option<&Value>) -> Result<Vec<i64>, String> {
    let ids = parse_document_ids(value)?;
    if ids.len() > MAX_IDS {
        return Err(format!(
            "invalid ids: at most {MAX_IDS} document ids per call, got {}",
            ids.len()
        ));
    }
    Ok(ids)
}

fn parse_document_ids(value: Option<&Value>) -> Result<Vec<i64>, String> {
    let invalid = |reason: &str| format!("invalid ids: {reason}");
    let parse = |text: &str| -> Result<i64, String> {
        match text.parse::<i64>() {
            Ok(id) if id > 0 => Ok(id),
            _ => Err(invalid("document ids are positive integers")),
        }
    };
    match value {
        None | Some(Value::Null) => Ok(Vec::new()),
        Some(Value::Array(items)) => items
            .iter()
            .map(|item| match item {
                Value::Number(number) => parse(&number.to_string()),
                _ => Err(invalid("document ids are positive integers")),
            })
            .collect(),
        Some(Value::String(text)) => text
            .split(|c: char| c == ',' || c.is_whitespace())
            .filter(|part| !part.is_empty())
            .map(parse)
            .collect(),
        Some(_) => Err(invalid("want an array of integers or a string")),
    }
}

pub(super) fn call(raw: Option<&str>, config: &ServerConfig) -> Result<Value, String> {
    let args = decode(
        raw,
        &[
            field("base_url", "BaseURL", Kind::Str),
            field("since", "Since", Kind::Str),
            field("limit", "Limit", Kind::I64),
            field("preserve_storage_paths", "PreserveStoragePaths", Kind::Bool),
            field("dry_run", "DryRun", Kind::Bool),
            field("deadline_seconds", "DeadlineSeconds", Kind::I64),
        ],
    )?;
    // `decode` has checked that the arguments are a JSON object (or null).
    let object: serde_json::Map<String, Value> = raw
        .and_then(|text| serde_json::from_str(text).ok())
        .unwrap_or_default();
    // The decoder matches keys case-insensitively; so does the refusal (M2).
    for (key, message) in REFUSED {
        let given = object.iter().any(|(name, value)| {
            !value.is_null() && symdesk_vault::dataset::go_equal_fold(key, name)
        });
        if given {
            return Err(message.to_owned());
        }
    }
    let limit = args.i64("limit");
    if limit < 0 {
        return Err("limit must be zero or positive".into());
    }
    let deadline_seconds = match args.i64("deadline_seconds") {
        0 => DEFAULT_DEADLINE_SECONDS,
        seconds if (1..=MAX_DEADLINE_SECONDS).contains(&seconds) => seconds,
        _ => {
            return Err(format!(
                "deadline_seconds must be between 1 and {MAX_DEADLINE_SECONDS} (default {DEFAULT_DEADLINE_SECONDS})"
            ));
        }
    };
    let ids = document_ids(object.get("ids"))?;
    let since = args.str("since");
    if !since.is_empty() && !valid_since(&since) {
        return Err(format!(
            "invalid since date: want YYYY-MM-DD, a calendar day (got {} characters)",
            since.chars().count()
        ));
    }

    let vault = configured_vault(config.vault.as_deref())?;
    let resolved = resolve(&vault)?;
    if resolved.vault.is_empty() {
        return Err("no vault configured".into());
    }

    // The endpoint: configuration first, then the environment variable the
    // importer's client has always read. The call may only repeat it.
    let configured = [
        resolved.paperless_base_url.clone(),
        std::env::var("PAPERLESS_URL").unwrap_or_default(),
    ]
    .into_iter()
    .map(|url| trim_url(&url).to_owned())
    .find(|url| !url.is_empty())
    .ok_or(
        "no Paperless instance configured: set SYMINGEST_PAPERLESS_BASE_URL or PAPERLESS_URL in the server environment",
    )?;
    let requested = args.str("base_url");
    if !requested.is_empty() && trim_url(&requested) != configured {
        return Err(
            "base_url differs from the configured Paperless instance and is not accepted: the server sends its API token only to the instance it is configured for"
                .into(),
        );
    }

    // The credential: a reference resolved here, the value used once and dropped.
    let reference = std::env::var(TOKEN_REFERENCE_VARIABLE)
        .ok()
        .filter(|value| !value.trim().is_empty())
        .unwrap_or_else(|| DEFAULT_TOKEN_REFERENCE.to_owned());
    let token = secretref::resolve(&reference, "")?;

    let mut pipeline = migrate_pipeline(
        &MigrateLocations {
            vault: &resolved.vault,
            archive: &resolved.archive,
            db_path: &resolved.db_path,
            ocr_lang: &resolved.ocr_lang,
            ollama_base_url: &resolved.ollama_base_url,
            ollama_model: &resolved.ollama_model,
        },
        Box::new(|_| {}),
    )?;
    let dry_run = args.bool("dry_run");
    let options = Options {
        base_url: configured,
        token,
        since,
        dry_run,
        limit: usize::try_from(limit).unwrap_or(0),
        ids,
        preserve_storage_paths: args.bool("preserve_storage_paths"),
        target_vault: resolved.vault.clone(),
        target_archive: resolved.archive.clone(),
        progress: Some(silent()),
        stderr: silent(),
        log: silent(),
        ..Options::default()
    };
    let bounded = options.limit > 0 || !options.ids.is_empty();
    let stop = Arc::new(AtomicBool::new(false));
    let mut options = options;
    options.cancel = Some(Arc::clone(&stop));
    // The residue an earlier import left when it was killed (see the module
    // notes in docs/mcp-ingest-migration.md).
    let _removed = sweep_import_residue(
        &std::env::temp_dir(),
        effective_uid(),
        SystemTime::now(),
        Duration::from_secs(u64::try_from(MAX_DEADLINE_SECONDS).unwrap_or(0)),
    );
    let deadline_at =
        Instant::now() + Duration::from_secs(u64::try_from(deadline_seconds).unwrap_or(0));
    // The OCR of each document is bounded too, by what is left of the deadline.
    pipeline.ocr_budget = Some(mcp_ocr_budget(deadline_at));
    let (outcome, reason) = bounded_run(&stop, &config.cancelled, deadline_at, || {
        run(&options, &pipeline)
    });
    if let Some(error) = outcome.error.as_deref()
        && reason.is_none()
    {
        return Err(format!("paperless import failed: {error}"));
    }
    let stats = outcome.stats.unwrap_or_default();
    let mut result = json!({
        "status": "success",
        "imported": stats.imported,
        "skipped": stats.skipped,
        "failed": stats.failed,
        "total": stats.total,
    });
    if let Some(reason) = reason {
        // A stopped call answers what it did; the rerun skips those documents.
        result["interrupted"] = json!(true);
        result["reason"] = json!(reason);
    }
    if bounded && !stats.selected_ids.is_empty() {
        result["selected_ids"] = json!(stats.selected_ids);
    }
    if let Some(audit) = &stats.audit {
        result["audit"] = serde_json::to_value(audit).map_err(|error| error.to_string())?;
    }
    if !stats.warnings.is_empty() {
        result["warnings"] = json!(stats.warnings);
    }
    encoded(&result)
}

/// The effective user id: the owner of the files this process creates.
#[allow(unsafe_code)]
fn effective_uid() -> u32 {
    // SAFETY: geteuid takes no arguments, has no preconditions and cannot fail.
    unsafe { libc::geteuid() }
}

/// Sets a flag when dropped.
struct RaiseOnDrop<'a>(&'a AtomicBool);

impl Drop for RaiseOnDrop<'_> {
    fn drop(&mut self) {
        self.0.store(true, Ordering::SeqCst);
    }
}

/// Runs the import until it ends or stops early. The stop flag `stop` is raised
/// when the server is cancelled (`server`: a write failed or input could not be
/// read) or when `deadline` has passed. Returns the outcome and, when the import
/// stopped because of that flag, why (`"cancelled"` or `"deadline"`).
/// A panic in the import propagates to the caller once the monitor has ended.
fn bounded_run(
    stop: &Arc<AtomicBool>,
    server: &AtomicBool,
    deadline_at: Instant,
    run_import: impl FnOnce() -> RunOutcome,
) -> (RunOutcome, Option<&'static str>) {
    let finished = AtomicBool::new(false);
    let expired = AtomicBool::new(false);
    thread::scope(|scope| {
        scope.spawn(|| {
            while !finished.load(Ordering::SeqCst) {
                if server.load(Ordering::SeqCst) {
                    stop.store(true, Ordering::SeqCst);
                    return;
                }
                if Instant::now() >= deadline_at {
                    expired.store(true, Ordering::SeqCst);
                    stop.store(true, Ordering::SeqCst);
                    return;
                }
                thread::sleep(Duration::from_millis(20));
            }
        });
        // Ends the monitor on every exit from this closure, a panic included;
        // `thread::scope` joins the monitor before it propagates the panic.
        let _release_monitor = RaiseOnDrop(&finished);
        let outcome = run_import();
        let interrupted = outcome
            .error
            .as_deref()
            .is_some_and(|error| error.contains(CANCELED));
        let reason = interrupted.then(|| {
            if server.load(Ordering::SeqCst) {
                "cancelled"
            } else if expired.load(Ordering::SeqCst) {
                "deadline"
            } else {
                "cancelled"
            }
        });
        (outcome, reason)
    })
}

#[cfg(test)]
mod tests {
    use std::{
        panic::{AssertUnwindSafe, catch_unwind},
        sync::mpsc,
    };

    use symdesk_ingest::paperless_run::Stats;

    use super::*;

    /// A panic inside the import ends the call promptly: the monitor does not
    /// wait for the deadline, and the next call runs normally.
    #[test]
    fn a_panicking_import_releases_the_monitor_before_the_deadline() {
        let (sender, receiver) = mpsc::channel();
        thread::spawn(move || {
            let stop = Arc::new(AtomicBool::new(false));
            let server = Arc::new(AtomicBool::new(false));
            let far = Instant::now() + Duration::from_secs(3600);
            let panicked = catch_unwind(AssertUnwindSafe(|| {
                bounded_run(&stop, &server, far, || -> RunOutcome {
                    panic!("import panicked")
                })
            }));
            let next = bounded_run(&stop, &server, far, || RunOutcome {
                stats: Some(Stats::default()),
                error: None,
            });
            let _ = sender.send((panicked.is_err(), next.0.stats.is_some()));
        });
        let (panicked, next_answered) = receiver
            .recv_timeout(Duration::from_secs(10))
            .expect("bounded_run did not return within 10 s of its import panicking");
        assert!(panicked, "the panic reached the caller");
        assert!(next_answered, "the next import ran after the panic");
    }

    /// The bounds the import contract states: a download and a default call
    /// deadline of an hour, a six-hour cap, and the OCR bound of the MCP path.
    #[test]
    fn default_bounds_are_pinned() {
        assert_eq!(DEFAULT_DEADLINE_SECONDS, 3600);
        assert_eq!(MAX_DEADLINE_SECONDS, 21_600);
        assert_eq!(
            symdesk_ingest::paperless::DOWNLOAD_TIMEOUT,
            Duration::from_secs(600)
        );
    }
}
