//! Ingest-store tools: classification rules (`desk_rules_*`), ingestion
//! (`desk_ingest`, `desk_ingest_jobs`, `desk_ingest_retry`, `desk_ingest_reocr`)
//! and the legacy aliases (`list_rules`, `add_rule`, `delete_rule`,
//! `ingest_file`, `list_jobs`, `retry_job`, `reocr`). Go registers each alias
//! as the same handler as its canonical tool.
use serde_json::{Value, json};

use super::{
    ServerConfig,
    args::{Args, Kind, decode, decode_with_synonyms, field},
    read::encoded,
};
use crate::ingest_common::{
    SCHEMA_VERSION, configured_vault, go_abs, go_clean, open_store, resolve,
};
use symdesk_ingest::pipeline::IngestOptions;

/// Go `list_jobs` pages: the canonical `desk_ingest_jobs` answers the first 100.
const CANONICAL_JOBS_PAGE: i64 = 100;
/// Page size when the symingest `list_jobs` asks for all of them.
const ALL_JOBS_PAGE: i64 = 500;

/// A value given under its symdesk key and, as a synonym, under its symingest key.
/// Given under both with different values it is a tool error; the one given wins.
fn synonym_text(args: &Args, canonical: &str, legacy: &str) -> Result<String, String> {
    let (first, second) = (args.str(canonical), args.str(legacy));
    if !first.is_empty() && !second.is_empty() && first != second {
        return Err(format!(
            "{canonical} and {legacy} differ: give one of them, or the same value"
        ));
    }
    Ok(if first.is_empty() { second } else { first })
}

/// The integer form of `synonym_text`.
fn synonym_i64(args: &Args, canonical: &str, legacy: &str) -> Result<i64, String> {
    match (args.has(canonical), args.has(legacy)) {
        (true, true) if args.i64(canonical) != args.i64(legacy) => Err(format!(
            "{canonical} and {legacy} differ: give one of them, or the same value"
        )),
        (false, true) => Ok(args.i64(legacy)),
        _ => Ok(args.i64(canonical)),
    }
}

/// Whether two locations name the same directory, both made absolute and clean the
/// way the Go tools did. Anything else is not the configured location.
fn same_location(requested: &str, configured: &str) -> bool {
    let normal = |path: &str| go_abs(path).map(|absolute| go_clean(&absolute)).ok();
    matches!((normal(requested), normal(configured)), (Some(a), Some(b)) if a == b)
}

/// The symingest `ingest_file` tags: a JSON array of strings (last duplicate wins).
fn preset_tags(raw: Option<&str>) -> Result<Vec<String>, String> {
    let mut tags = Vec::new();
    // `decode` has checked the object already; anything else carries no tags.
    let Some(text) = raw.filter(|text| text.trim_start().starts_with('{')) else {
        return Ok(tags);
    };
    for (key, token) in super::go_raw_fields(text)?.0 {
        if !symdesk_vault::dataset::go_equal_fold("tags", &key) || token.get() == "null" {
            continue;
        }
        tags = serde_json::from_str::<Vec<String>>(token.get()).map_err(|_| {
            format!(
                "json: cannot unmarshal {} into Go struct field .tags of type []string",
                super::go_json_type(token.get())
            )
        })?;
    }
    Ok(tags)
}

/// A Tesseract language code as the tool passes it on: letters, digits, `_` and
/// `+` (`eng`, `deu+eng`). Anything else would be an option or a path.
fn valid_lang(lang: &str) -> bool {
    !lang.is_empty()
        && lang
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_' || byte == b'+')
}

pub(super) fn canonical(name: &str) -> Option<&'static str> {
    Some(match name {
        "desk_rules_list" | "list_rules" => "desk_rules_list",
        "desk_rules_add" | "add_rule" => "desk_rules_add",
        "desk_rules_update" => "desk_rules_update",
        "desk_rules_delete" | "delete_rule" => "desk_rules_delete",
        "desk_ingest" | "ingest_file" => "desk_ingest",
        "desk_ingest_jobs" | "list_jobs" => "desk_ingest_jobs",
        "desk_ingest_retry" | "retry_job" => "desk_ingest_retry",
        "desk_ingest_reocr" | "reocr" => "desk_ingest_reocr",
        _ => return None,
    })
}

/// Tools that mutate the store: only registered with `--allow-write`.
pub(super) fn is_write(canonical: &str) -> bool {
    !matches!(canonical, "desk_rules_list" | "desk_ingest_jobs")
}

fn store(config: &ServerConfig) -> Result<symdesk_ingest::Store, String> {
    // Go `ingestOptions(cfg)`: the root configuration with the vault flag applied.
    let vault = configured_vault(config.vault.as_deref())?;
    let resolved = resolve(&vault)?;
    open_store(&resolved)
}

pub(super) fn call(name: &str, raw: Option<&str>, config: &ServerConfig) -> Result<Value, String> {
    match canonical(name).unwrap_or_default() {
        "desk_rules_list" => {
            let store = store(config)?;
            let rules = store.list_rules().map_err(|error| error.to_string())?;
            let rules: Vec<Value> = rules
                .unwrap_or_default()
                .iter()
                .map(crate::rules_cli::rule_value)
                .collect();
            encoded(&json!({"rules": rules, "schema_version": SCHEMA_VERSION}))
        }
        "desk_rules_add" => {
            let args = decode(
                raw,
                &[
                    field("pattern", "Pattern", Kind::Str),
                    field("kind", "Kind", Kind::Str),
                    field("value", "Value", Kind::Str),
                ],
            )?;
            let (pattern, kind, value) = (args.str("pattern"), args.str("kind"), args.str("value"));
            if pattern.is_empty() || kind.is_empty() || value.is_empty() {
                return Err("pattern, kind and value are required".into());
            }
            let store = store(config)?;
            let rule = store.add_rule(&pattern, &kind, &value)?;
            encoded(
                &json!({"rule": crate::rules_cli::rule_value(&rule), "schema_version": SCHEMA_VERSION}),
            )
        }
        "desk_rules_update" => {
            let args = decode(
                raw,
                &[
                    field("id", "ID", Kind::I64),
                    field("pattern", "Pattern", Kind::Str),
                    field("kind", "Kind", Kind::Str),
                    field("value", "Value", Kind::Str),
                ],
            )?;
            let (id, pattern, kind, value) = (
                args.i64("id"),
                args.str("pattern"),
                args.str("kind"),
                args.str("value"),
            );
            if id == 0 || pattern.is_empty() || kind.is_empty() || value.is_empty() {
                return Err("id, pattern, kind and value are required".into());
            }
            let store = store(config)?;
            let rule = store.update_rule(id, &pattern, &kind, &value)?;
            encoded(
                &json!({"rule": crate::rules_cli::rule_value(&rule), "schema_version": SCHEMA_VERSION}),
            )
        }
        "desk_rules_delete" => {
            let args = decode_with_synonyms(
                raw,
                &[field("id", "ID", Kind::I64)],
                &[field("rule_id", "RuleID", Kind::I64)],
            )?;
            let id = synonym_i64(&args, "id", "rule_id")?;
            if id == 0 {
                return Err("id is required".into());
            }
            let store = store(config)?;
            store.delete_rule(id)?;
            encoded(&json!({"deleted": true, "id": id, "schema_version": SCHEMA_VERSION}))
        }
        "desk_ingest" => {
            let args = decode_with_synonyms(
                raw,
                &[field("source_path", "SourcePath", Kind::Str)],
                &[field("path", "Path", Kind::Str)],
            )?;
            let source = synonym_text(&args, "source_path", "path")?;
            if source.is_empty() {
                return Err("source_path is required".into());
            }
            // The symingest locations and presets. The locations may only name the
            // configured vault and archive; the presets override the rules.
            let options = decode(
                raw,
                &[
                    field("vault_path", "VaultPath", Kind::Str),
                    field("archive_path", "ArchivePath", Kind::Str),
                    field("category", "Category", Kind::Str),
                    field("correspondent", "Correspondent", Kind::Str),
                    field("document_type", "DocumentType", Kind::Str),
                ],
            )?;
            let resolved = resolve(&configured_vault(config.vault.as_deref())?)?;
            for (name, configured) in [
                ("vault_path", resolved.vault.as_str()),
                ("archive_path", resolved.archive.as_str()),
            ] {
                let requested = options.str(name);
                if !requested.is_empty() && !same_location(&requested, configured) {
                    return Err(format!(
                        "{name} must be the configured location ({configured}): the server writes only there"
                    ));
                }
            }
            let presets = IngestOptions {
                preset_category: options.str("category"),
                preset_tags: preset_tags(raw)?,
                preset_correspondent: options.str("correspondent"),
                preset_document_type: options.str("document_type"),
                ..IngestOptions::default()
            };
            let any_preset = !presets.preset_category.is_empty()
                || !presets.preset_tags.is_empty()
                || !presets.preset_correspondent.is_empty()
                || !presets.preset_document_type.is_empty();
            let (root, mut sidecar) = super::open_sidecar(config)?;
            let outcome = crate::ingest_cli::service_ingest_with(
                &root,
                &mut sidecar,
                &source,
                any_preset.then_some(&presets),
            );
            crate::ingest_cli::close_sidecar(sidecar);
            encoded(&json!({"path": outcome?}))
        }
        "desk_ingest_jobs" => {
            // Go decodes no arguments for the canonical tool; the service is opened first.
            let limit = list_limit(name, raw)?;
            let (root, sidecar) = super::open_sidecar(config)?;
            crate::ingest_cli::close_sidecar(sidecar);
            encoded(&jobs(&root, limit)?)
        }
        "desk_ingest_retry" => {
            let args = decode_with_synonyms(
                raw,
                &[field("id", "ID", Kind::Str)],
                &[field("job_id", "JobID", Kind::I64)],
            )?;
            let id = if args.has("job_id") {
                // The symingest tool took an integer; the same job named twice must agree.
                let job = args.i64("job_id").to_string();
                let given = args.str("id");
                if !given.is_empty() && given.trim() != job {
                    return Err("id and job_id differ: give one of them, or the same job".into());
                }
                job
            } else {
                args.str("id")
            };
            let (_, sidecar) = super::open_sidecar(config)?;
            crate::ingest_cli::close_sidecar(sidecar);
            retry(&id)?;
            encoded(&json!({"status": "ok"}))
        }
        "desk_ingest_reocr" => reocr(raw, config),
        other => Err(format!("Unknown tool: {other}")),
    }
}

/// The page size the call asks for. The canonical tool takes no arguments and
/// answers the first page (`None`). The symingest `list_jobs` takes `limit`: a
/// positive value caps the list; absent, zero or negative is Go's "all jobs", and a
/// non-object argument (recorded as ignored) is the same as no argument.
fn list_limit(name: &str, raw: Option<&str>) -> Result<Option<i64>, String> {
    if name != "list_jobs" {
        return Ok(None);
    }
    if raw.is_some_and(|text| text.trim_start().starts_with('{')) {
        let args = decode_with_synonyms(raw, &[], &[field("limit", "Limit", Kind::Int)])?;
        return Ok(Some(args.i64("limit")));
    }
    Ok(Some(0))
}

/// Go `Jobs`: the vault's jobs, marshalled through a generic value, so keys come
/// out sorted and an empty queue is `[]`. `limit` as `list_limit` gives it.
fn jobs(root: &std::path::Path, limit: Option<i64>) -> Result<Value, String> {
    let root_text = root.to_string_lossy().into_owned();
    let resolved = resolve(&root_text)?;
    let store = open_store(&resolved)?;
    let vault_root = match crate::ingest_common::go_abs(&root_text) {
        Ok(absolute) => crate::ingest_common::go_clean(&absolute),
        Err(_) => root_text,
    };
    let mut listed = Vec::new();
    match limit {
        None => {
            let (page, _total) = store
                .list_jobs_page(&vault_root, CANONICAL_JOBS_PAGE, 0)
                .map_err(|error| format!("list jobs: {error}"))?;
            listed.extend(page.unwrap_or_default());
        }
        Some(count) if count > 0 => {
            let (page, _total) = store
                .list_jobs_page(&vault_root, count, 0)
                .map_err(|error| format!("list jobs: {error}"))?;
            listed.extend(page.unwrap_or_default());
        }
        Some(_) => {
            let mut offset = 0_i64;
            loop {
                let (page, total) = store
                    .list_jobs_page(&vault_root, ALL_JOBS_PAGE, offset)
                    .map_err(|error| format!("list jobs: {error}"))?;
                let page = page.unwrap_or_default();
                let fetched = i64::try_from(page.len()).unwrap_or(i64::MAX);
                listed.extend(page);
                offset = offset.saturating_add(fetched);
                if fetched == 0 || offset >= total {
                    break;
                }
            }
        }
    }
    let mut out = Vec::new();
    for job in listed {
        let mut object = serde_json::Map::new();
        object.insert("attempts".into(), json!(job.attempts));
        object.insert("created_at".into(), json!(job.created_at));
        object.insert("document_id".into(), json!(job.document_id));
        object.insert("id".into(), json!(job.id));
        object.insert("kind".into(), json!(job.kind));
        if let Some(error) = job.last_error.filter(|error| !error.is_empty()) {
            object.insert("last_error".into(), json!(error));
        }
        object.insert("source_path".into(), json!(job.source_path));
        object.insert("status".into(), json!(job.status));
        object.insert("updated_at".into(), json!(job.updated_at));
        out.push(Value::Object(object));
    }
    Ok(Value::Array(out))
}

/// Go `ingest.IngestRetry`.
fn retry(job: &str) -> Result<(), String> {
    let trimmed = job.trim_matches(|c: char| c.is_whitespace());
    let id: i64 = trimmed.parse().map_err(|error: std::num::ParseIntError| {
        let reason = match error.kind() {
            std::num::IntErrorKind::PosOverflow | std::num::IntErrorKind::NegOverflow => {
                "value out of range"
            }
            _ => "invalid syntax",
        };
        format!(
            "invalid job ID {}: strconv.ParseInt: parsing {}: {reason}",
            symdesk_vault::go_quote(job),
            symdesk_vault::go_quote(trimmed)
        )
    })?;
    let resolved = resolve("")?;
    let mut store = open_store(&resolved)?;
    store
        .retry_job(id)
        .map_err(|error| format!("retry job {id}: {error}"))
}

fn reocr(raw: Option<&str>, config: &ServerConfig) -> Result<Value, String> {
    use crate::ingest_cli::ReocrFailure;
    let args = decode_with_synonyms(
        raw,
        &[
            field("document_id", "DocumentID", Kind::I64),
            field("archive_path", "ArchivePath", Kind::Str),
            field("source", "Source", Kind::Str),
        ],
        &[
            field("lang", "Lang", Kind::Str),
            field("vault_path", "VaultPath", Kind::Str),
        ],
    )?;
    let document_id = args.i64("document_id");
    let mut archive_path = args.str("archive_path");
    if !args.str("source").is_empty() && archive_path.is_empty() {
        archive_path = args.str("source");
    }
    if archive_path.is_empty() && document_id == 0 {
        return Err("document_id or archive_path is required".into());
    }
    if !archive_path.is_empty() && document_id != 0 {
        return Err("provide either document_id or archive_path, not both".into());
    }
    let vault = configured_vault(config.vault.as_deref())?;
    let vault_path = args.str("vault_path");
    if !vault_path.is_empty() && !same_location(&vault_path, &vault) {
        return Err(format!(
            "vault_path must be the configured vault ({vault}): the server writes notes only there"
        ));
    }
    let lang = args.str("lang");
    let lang = lang.trim();
    if !lang.is_empty() && !valid_lang(lang) {
        return Err("lang must be a Tesseract language code such as eng or deu+eng".into());
    }
    match crate::ingest_cli::reprocess(&vault, document_id, &archive_path, lang) {
        Ok((document, job_id, status, output)) => encoded(&json!({
            "document_id": document,
            "job_id": job_id,
            "output_path": output,
            "schema_version": SCHEMA_VERSION,
            "status": status,
        })),
        Err(failure) => {
            // The legacy envelope reports not-found and missing-original
            // failures; every other failure is a bare tool error.
            let code = match &failure {
                ReocrFailure::NotFound(_) => "not_found",
                ReocrFailure::NoArchivedOriginal(_) => "no_archived_original",
                ReocrFailure::Plain(_) | ReocrFailure::Other(_) => {
                    return Err(failure.message().to_owned());
                }
            };
            encoded(&json!({
                "document_id": document_id,
                "error": {"code": code, "message": failure.message()},
                "schema_version": SCHEMA_VERSION,
                "status": "failed",
            }))
        }
    }
}
