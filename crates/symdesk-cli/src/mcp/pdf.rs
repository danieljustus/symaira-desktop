//! Canonical Go PDF tool handlers; filesystem/process policy stays in pdfops.
//!
//! The symingest names (`split_pdf`, `merge_pdf`, `rotate_pdf`) are the same
//! tools with their own argument names. Go accepted any path for them, and the
//! server does not widen what an agent can read or write: a call that names one
//! of those tools keeps its paths in the configured vault whatever argument names
//! it uses, and so does a call that uses a symingest argument name. The canonical
//! `desk_*` names keep the symdesk rule: their paths are used as given, unless the
//! call uses a symingest argument name.
use std::path::{Path, PathBuf};

use serde_json::{Value, json, value::RawValue};
use symdesk_render::pdfops::{self, Tools};

use super::{ServerConfig, go_json_type as value_type, go_raw_fields};
use crate::ingest_common::{go_abs, go_clean};

pub(super) fn canonical_name(name: &str) -> Option<&'static str> {
    match name {
        "desk_split_pdf" | "split_pdf" => Some("desk_split_pdf"),
        "desk_merge_pdf" | "merge_pdf" => Some("desk_merge_pdf"),
        "desk_rotate_pdf" | "rotate_pdf" => Some("desk_rotate_pdf"),
        _ => None,
    }
}

#[derive(Debug, Default, PartialEq)]
struct Arguments {
    input: String,
    at: String,
    output: String,
    inputs: Vec<String>,
    degrees: i64,
    pages: String,
}

// Decode the anonymous Go structs in ingest_tools.go, preserving source order,
// duplicate fields, case folding, null semantics and the numeric token itself.
// In particular, 90.0 and 9e1 are NOT Go int values even though both equal 90.
fn arguments(name: &str, raw: Option<&str>) -> Result<Arguments, String> {
    let raw = raw.ok_or_else(|| "unexpected end of JSON input".to_owned())?;
    let mut args = Arguments::default();
    let mut inputs_len = 0;
    if raw == "null" {
        return Ok(args);
    }
    if !raw.starts_with('{') {
        let target = match name {
            "desk_split_pdf" => {
                r#"struct { Input string "json:\"input\""; At string "json:\"at\""; OutputDir string "json:\"output_dir\"" }"#
            }
            "desk_merge_pdf" => {
                r#"struct { Inputs []string "json:\"inputs\""; Output string "json:\"output\"" }"#
            }
            "desk_rotate_pdf" => {
                r#"struct { Input string "json:\"input\""; Output string "json:\"output\""; Degrees int "json:\"degrees\""; Pages string "json:\"pages\"" }"#
            }
            _ => return Err(format!("Unknown tool: {name}")),
        };
        return Err(format!(
            "json: cannot unmarshal {} into Go value of type {target}",
            value_type(raw)
        ));
    }
    let fields = go_raw_fields(raw)?;
    let permitted: &[&str] = match name {
        "desk_split_pdf" => &["input", "at", "output_dir"],
        "desk_merge_pdf" => &["inputs", "output"],
        "desk_rotate_pdf" => &["input", "output", "degrees", "pages"],
        _ => return Err(format!("Unknown tool: {name}")),
    };
    for (key, value) in fields.0 {
        let Some(&field) = permitted
            .iter()
            .find(|field| symdesk_vault::dataset::go_equal_fold(&key, field))
        else {
            continue;
        };
        let raw = value.get();
        match field {
            "inputs" => {
                if raw == "null" {
                    args.inputs.clear();
                    inputs_len = 0;
                } else if raw.starts_with('[') {
                    let values: Vec<Box<RawValue>> =
                        serde_json::from_str(raw).map_err(|error| error.to_string())?;
                    // Go reuses a slice's backing array across duplicate keys.
                    // Null string elements leave the previous element unchanged.
                    inputs_len = values.len();
                    if inputs_len == 0 {
                        args.inputs.clear();
                    } else if inputs_len > args.inputs.len() {
                        args.inputs.resize(inputs_len, String::new());
                    }
                    for (target, value) in args.inputs.iter_mut().zip(values) {
                        decode_string(target, value.get(), field)?;
                    }
                } else {
                    return Err(field_error(value_type(raw), field, "[]string"));
                }
            }
            "degrees" => {
                if raw != "null" {
                    if value_type(raw) != "number" {
                        return Err(field_error(value_type(raw), field, "int"));
                    }
                    args.degrees = raw
                        .parse::<i64>()
                        .map_err(|_| field_error(&format!("number {raw}"), field, "int"))?;
                }
            }
            _ => {
                let target = match field {
                    "input" => &mut args.input,
                    "at" => &mut args.at,
                    "output" | "output_dir" => &mut args.output,
                    "pages" => &mut args.pages,
                    _ => unreachable!("permitted fields above"),
                };
                decode_string(target, raw, field)?;
            }
        }
    }
    args.inputs.truncate(inputs_len);
    Ok(args)
}

fn field_error(value_type: &str, field: &str, target: &str) -> String {
    format!("json: cannot unmarshal {value_type} into Go struct field .{field} of type {target}")
}

fn decode_string(target: &mut String, raw: &str, field: &str) -> Result<(), String> {
    if raw == "null" {
        return Ok(());
    }
    if !raw.starts_with('"') {
        return Err(field_error(value_type(raw), field, "string"));
    }
    *target = serde_json::from_str(raw).map_err(|error| error.to_string())?;
    Ok(())
}

/// The symingest argument names of the three tools, each with the symdesk name
/// it stands for (`ingest/internal/mcp/pdf_tools.go`). `output_dir` and `ingest`
/// need no entry here: `output_dir` is already the symdesk name, and `ingest`
/// (below) has none.
const LEGACY_SYNONYMS: [(&str, &str, &str); 6] = [
    ("desk_split_pdf", "input_path", "input"),
    ("desk_split_pdf", "split_at", "at"),
    ("desk_merge_pdf", "input_paths", "inputs"),
    ("desk_merge_pdf", "output_path", "output"),
    ("desk_rotate_pdf", "input_path", "input"),
    ("desk_rotate_pdf", "output_path", "output"),
];
/// The symingest flag that ingests the generated PDFs into the vault.
const INGEST_KEY: &str = "ingest";

/// A call with its symingest names read as synonyms: the arguments in the
/// symdesk names, whether the call keeps its paths in the vault (`legacy`), and
/// the flag. `legacy` is set by a legacy tool name, by a legacy argument name, or
/// by the `ingest` flag.
struct Shape {
    raw: Option<String>,
    legacy: bool,
    ingest: bool,
}

/// A value given under both names must agree, as the symdesk and symingest
/// names of the same argument: the same value twice is accepted. `legacy_tool`
/// is whether the tool was called by a legacy name.
fn shape(name: &str, raw: Option<&str>, legacy_tool: bool) -> Result<Shape, String> {
    let Some(text) = raw.filter(|text| text.trim_start().starts_with('{')) else {
        return Ok(Shape {
            raw: raw.map(str::to_owned),
            legacy: legacy_tool,
            ingest: false,
        });
    };
    let fields = go_raw_fields(text)?.0;
    // The last non-null value of a key, as Go's struct decoding keeps it.
    let given = |key: &str| {
        fields
            .iter()
            .rev()
            .find(|(field, token)| {
                symdesk_vault::dataset::go_equal_fold(field, key) && token.get() != "null"
            })
            .map(|(_, token)| token.get().to_owned())
    };
    let mut legacy = legacy_tool;
    let mut renamed: Vec<(&str, String)> = Vec::new();
    let mut dropped: Vec<&str> = Vec::new();
    for (legacy_key, canonical_key) in LEGACY_SYNONYMS
        .iter()
        .filter(|(tool, _, _)| *tool == name)
        .map(|(_, legacy_key, canonical_key)| (*legacy_key, *canonical_key))
    {
        let Some(token) = given(legacy_key) else {
            continue;
        };
        legacy = true;
        dropped.push(legacy_key);
        match given(canonical_key) {
            Some(canonical) => {
                let agree = serde_json::from_str::<Value>(&canonical).ok()
                    == serde_json::from_str::<Value>(&token).ok();
                if !agree {
                    return Err(format!(
                        "{canonical_key} and {legacy_key} differ: give one of them, or the same value"
                    ));
                }
            }
            None => renamed.push((canonical_key, token)),
        }
    }
    let ingest = match given(INGEST_KEY) {
        None => false,
        Some(token) => {
            legacy = true;
            match token.as_str() {
                "true" => true,
                "false" => false,
                other => {
                    return Err(format!(
                        "json: cannot unmarshal {} into Go struct field .{INGEST_KEY} of type bool",
                        value_type(other)
                    ));
                }
            }
        }
    };
    if !legacy {
        return Ok(Shape {
            raw: raw.map(str::to_owned),
            legacy,
            ingest,
        });
    }
    let mut members: Vec<String> = Vec::new();
    for (key, token) in &fields {
        if dropped
            .iter()
            .any(|legacy_key| symdesk_vault::dataset::go_equal_fold(key, legacy_key))
        {
            continue;
        }
        members.push(member(key, token.get()));
    }
    for (canonical_key, token) in &renamed {
        members.push(member(canonical_key, token));
    }
    Ok(Shape {
        raw: Some(format!("{{{}}}", members.join(","))),
        legacy,
        ingest,
    })
}

fn member(key: &str, token: &str) -> String {
    format!("{}:{token}", serde_json::to_string(key).unwrap_or_default())
}

pub(super) fn call(
    called: &str,
    raw: Option<&str>,
    config: &ServerConfig,
) -> Result<Value, String> {
    let name = canonical_name(called).ok_or_else(|| format!("Unknown tool: {called}"))?;
    // The tool name that was called decides the containment, not only the argument names.
    let shape = shape(name, raw, name != called)?;
    let mut args = arguments(name, shape.raw.as_deref())?;
    let tools = Tools::default();
    let ctx = &config.pdf_context;
    match name {
        "desk_split_pdf" => {
            // symingest: without output_dir the parts go next to the input.
            if shape.legacy && args.output.is_empty() && !args.input.is_empty() {
                args.output = default_parts_dir(&args.input);
            }
            if args.input.is_empty() || args.at.is_empty() || args.output.is_empty() {
                return Err("input, at and output_dir are required".into());
            }
            // Go checks availability BEFORE touching/validating the input.
            if !on_path("pdfinfo") || !on_path("qpdf") {
                return Err("PDF splitting requires pdfinfo and qpdf on PATH".into());
            }
            let (input, output) = locations(config, &shape, &args.input, &args.output)?;
            let parts = pdfops::split_pdf_at_spec(ctx, &tools, &input, &args.at, &output)?;
            answer(config, &shape, json!({"parts": parts}), &parts)
        }
        "desk_merge_pdf" => {
            if args.inputs.len() < 2 {
                return Err("at least two input PDFs are required".into());
            }
            if args.output.is_empty() {
                return Err("output is required".into());
            }
            let vault = vault_for(config, &shape)?;
            let inputs = args
                .inputs
                .iter()
                .map(|input| contained(&shape, vault.as_deref(), input))
                .collect::<Result<Vec<_>, _>>()?;
            let output = contained(&shape, vault.as_deref(), &args.output)?;
            pdfops::merge_pdfs(ctx, &tools, &inputs, &output)?;
            answer(
                config,
                &shape,
                json!({"output": args.output}),
                std::slice::from_ref(&output),
            )
        }
        "desk_rotate_pdf" => {
            if args.input.is_empty() || args.output.is_empty() {
                return Err("input and output are required".into());
            }
            let (input, output) = locations(config, &shape, &args.input, &args.output)?;
            pdfops::rotate_pdf(ctx, &tools, &input, &output, args.degrees, &args.pages)?;
            answer(
                config,
                &shape,
                json!({"output": args.output}),
                std::slice::from_ref(&output),
            )
        }
        _ => unreachable!("canonical PDF names above"),
    }
}

/// The vault a legacy call must keep its paths in; `None` for a symdesk call.
fn vault_for(config: &ServerConfig, shape: &Shape) -> Result<Option<String>, String> {
    if !shape.legacy {
        return Ok(None);
    }
    let vault = crate::resolve_vault(config.vault.as_deref())?;
    Ok(Some(vault.to_string_lossy().into_owned()))
}

/// The paths a call works on: as given for a symdesk call, inside the vault for a
/// symingest one.
fn locations(
    config: &ServerConfig,
    shape: &Shape,
    input: &str,
    output: &str,
) -> Result<(String, String), String> {
    let vault = vault_for(config, shape)?;
    Ok((
        contained(shape, vault.as_deref(), input)?,
        contained(shape, vault.as_deref(), output)?,
    ))
}

fn contained(shape: &Shape, vault: Option<&str>, path: &str) -> Result<String, String> {
    match vault {
        Some(vault) => inside_vault(path, vault),
        None if shape.legacy => Err("no vault configured".into()),
        None => Ok(path.to_owned()),
    }
}

/// The absolute, cleaned form of `path` when it lies inside `vault`. The location
/// is judged after the links of its existing part are followed, so a link inside
/// the vault that leads out is refused.
fn inside_vault(path: &str, vault: &str) -> Result<String, String> {
    let absolute = go_clean(&go_abs(path)?);
    let root = go_clean(&go_abs(vault)?);
    match (resolved(Path::new(&absolute)), resolved(Path::new(&root))) {
        (Some(location), Some(root)) if location.starts_with(&root) => Ok(absolute),
        _ => Err(format!(
            "{path} must be inside the configured vault ({vault}): the PDF tools read and write only there"
        )),
    }
}

/// `path` with the links of its existing part followed; `None` when that part
/// cannot be resolved (a dangling link, for one).
fn resolved(path: &Path) -> Option<PathBuf> {
    let mut existing = path;
    let mut missing = Vec::new();
    while std::fs::symlink_metadata(existing).is_err() {
        missing.push(existing.file_name()?.to_owned());
        existing = existing.parent()?;
    }
    let mut location = std::fs::canonicalize(existing).ok()?;
    for name in missing.iter().rev() {
        location.push(name);
    }
    Some(location)
}

/// Go's default output directory of `split_pdf`: the input without its extension,
/// plus `.parts`.
fn default_parts_dir(input: &str) -> String {
    let absolute = go_abs(input).unwrap_or_else(|_| input.to_owned());
    let name_start = absolute.rfind('/').map_or(0, |slash| slash + 1);
    let stem_end = absolute[name_start..]
        .rfind('.')
        .map_or(absolute.len(), |dot| name_start + dot);
    format!("{}.parts", &absolute[..stem_end])
}

/// The answer, plus `ingested_paths` when the call asked for ingestion: each
/// generated PDF goes through the normal ingest pipeline, as Go did.
fn answer(
    config: &ServerConfig,
    shape: &Shape,
    mut result: Value,
    outputs: &[String],
) -> Result<Value, String> {
    if shape.ingest {
        let (root, mut sidecar) = super::open_sidecar(config)?;
        let mut notes = Vec::with_capacity(outputs.len());
        for output in outputs {
            match crate::ingest_cli::service_ingest_with(&root, &mut sidecar, output, None) {
                Ok(note) => notes.push(note),
                Err(error) => {
                    crate::ingest_cli::close_sidecar(sidecar);
                    return Err(format!("ingest generated PDF {output}: {error}"));
                }
            }
        }
        crate::ingest_cli::close_sidecar(sidecar);
        result["ingested_paths"] = json!(notes);
    }
    Ok(result)
}

// Availability only, without executing a tool or opening a vault. The renderer
// deliberately keeps its resolver private; actual execution uses its facade.
fn on_path(name: &str) -> bool {
    let names = [name.to_owned()];
    for dir in std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default()) {
        for name in &names {
            let path = dir.join(name);
            if executable(&path) {
                return path.is_absolute(); // exec.ErrDot for a relative PATH hit.
            }
        }
    }
    false
}

fn executable(path: &Path) -> bool {
    std::fs::metadata(path).is_ok_and(|metadata| {
        if !metadata.is_file() {
            return false;
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            metadata.permissions().mode() & 0o111 != 0
        }
        #[cfg(not(unix))]
        {
            true
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Go: `strings.TrimSuffix(inputPath, filepath.Ext(inputPath)) + ".parts"`.
    /// `filepath.Ext` takes the suffix from the last dot of the final element, so
    /// a dot in a directory is no extension and a leading dot is one.
    #[test]
    fn legacy_default_parts_dir_matches_go_input_without_extension() {
        for (input, parts) in [
            ("/vault/doc.pdf", "/vault/doc.parts"),
            ("/vault/a.b.pdf", "/vault/a.b.parts"),
            ("/vault/doc.tar.gz", "/vault/doc.tar.parts"),
            ("/vault/no-extension", "/vault/no-extension.parts"),
            ("/vault.d/no-extension", "/vault.d/no-extension.parts"),
            ("/vault/.hidden", "/vault/.parts"),
            ("/vault//sub/../doc.pdf", "/vault/doc.parts"),
        ] {
            assert_eq!(default_parts_dir(input), parts, "{input}");
        }
    }

    #[test]
    fn pdf_raw_arguments_keep_go_order_numbers_and_nulls() {
        let args = arguments("desk_rotate_pdf", Some(
            r#"{"Input":"keep","input":null,"DEGREES":90,"degrees":null,"pages":"","unknown":false}"#,
        )).unwrap();
        assert_eq!(args.input, "keep");
        assert_eq!(args.degrees, 90);
        for token in ["90.0", "9e1", "9223372036854775808", "-9223372036854775809"] {
            let raw = format!("{{\"degrees\":{token}}}");
            assert_eq!(
                arguments("desk_rotate_pdf", Some(&raw)).unwrap_err(),
                field_error(&format!("number {token}"), "degrees", "int")
            );
        }
        assert_eq!(
            arguments("desk_rotate_pdf", Some(r#"{"pages":false,"input":1}"#)).unwrap_err(),
            field_error("bool", "pages", "string")
        );
        assert_eq!(
            arguments("desk_rotate_pdf", Some(r#"{"degrees":false,"degrees":90}"#)).unwrap_err(),
            field_error("bool", "degrees", "int")
        );
        let args = arguments(
            "desk_merge_pdf",
            Some(r#"{"inputs":["one","two"],"inputs":[null,"three"]}"#),
        )
        .unwrap();
        assert_eq!(args.inputs, ["one", "three"]);
        let args = arguments(
            "desk_merge_pdf",
            Some(r#"{"inputs":["one","two"],"inputs":["three"],"inputs":[null,null]}"#),
        )
        .unwrap();
        assert_eq!(args.inputs, ["three", "two"]);
        let args = arguments(
            "desk_merge_pdf",
            Some(r#"{"inputs":["one","two"],"inputs":[],"inputs":[null,null]}"#),
        )
        .unwrap();
        assert_eq!(args.inputs, ["", ""]);
        let args = arguments(
            "desk_merge_pdf",
            Some(r#"{"inputs":["one","two"],"inputs":null}"#),
        )
        .unwrap();
        assert!(args.inputs.is_empty());
        assert_eq!(
            arguments("desk_merge_pdf", Some(r#"{"inputs":[false]}"#)).unwrap_err(),
            field_error("bool", "inputs", "string")
        );
    }
}
