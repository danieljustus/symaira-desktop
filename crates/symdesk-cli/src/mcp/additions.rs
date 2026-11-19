//! MCP tools that did not exist in the Go oracle (docs/rust-port/mcp-additions.md).
//!
//! The recorded catalogs (`assets/tools-read-only.json`, `tools-read-write.json`)
//! are history and never change. New tools are declared in
//! `assets/tools-additions.json`; `tools/list` is the recorded catalog bytes plus
//! the declared tools appended behind them. The integration tests include this
//! file, so it depends on std, serde and the journal library only.
use std::sync::OnceLock;

use serde::Deserialize;
use serde_json::{Map, Value, json};

const RECORDED_READ_ONLY: &str = include_str!("assets/tools-read-only.json");
const RECORDED_READ_WRITE: &str = include_str!("assets/tools-read-write.json");
const TABLE: &str = include_str!("assets/tools-additions.json");

/// Words no added tool may carry: a tool that decides approvals would let an
/// agent grant what the journal reserves for a human.
const APPROVAL_WORDS: &[&str] = &["approve", "grant", "decide"];

/// Whether the tool changes anything, reviewed here and checked against the
/// owning library.
#[derive(Debug, Clone, Copy, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "kebab-case")]
pub enum Mode {
    ReadOnly,
    Write,
}

/// Where the description, schema and handler come from.
#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
#[serde(tag = "source", rename_all = "lowercase", deny_unknown_fields)]
pub enum Definition {
    /// The linked-in project journal (`symroom_cli`).
    Symroom,
    /// Description and input schema reviewed in the table itself, for a tool
    /// whose handler lives in this crate (`import_paperless`, desktop#1400). The
    /// text is part of the reviewed surface: `tests/mcp_additions.rs` pins it.
    Inline {
        description: String,
        input_schema: Value,
    },
}

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Addition {
    pub name: String,
    pub mode: Mode,
    pub definition: Definition,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct File {
    schema_version: u32,
    additions: Vec<Addition>,
}

#[derive(Deserialize)]
struct Catalog {
    tools: Vec<Named>,
}

#[derive(Deserialize)]
struct Named {
    name: String,
}

/// Aliases the recorded dispatch (`recorded_tool_admitted`) accepts next to the
/// canonical names: the Go server's pre-`desk_` tool names. A recorded name always
/// wins at dispatch, so an addition equal to one would be listed but unreachable;
/// `check` therefore treats them as taken even if a catalog stops listing them.
/// The unit test `every_recorded_dispatch_name_is_protected_from_additions` in
/// `src/mcp.rs` fails when dispatch learns a name that is neither listed nor here.
pub const RECORDED_ALIASES: &[&str] = &[
    "search_documents",
    "list_documents",
    "list_rules",
    "add_rule",
    "delete_rule",
    "ingest_file",
    "list_jobs",
    "retry_job",
    "reocr",
    "split_pdf",
    "merge_pdf",
    "rotate_pdf",
];

/// `catalog` plus every recorded alias not already in it.
pub fn with_aliases(mut catalog: Vec<String>) -> Vec<String> {
    for alias in RECORDED_ALIASES {
        if !catalog.iter().any(|name| name == alias) {
            catalog.push((*alias).to_owned());
        }
    }
    catalog
}

/// Names of every recorded tool, in either mode, and the aliases the recorded
/// dispatch accepts.
pub fn recorded_names() -> Vec<String> {
    let mut names = Vec::new();
    for text in [RECORDED_READ_ONLY, RECORDED_READ_WRITE] {
        let catalog: Catalog = serde_json::from_str(text).expect("recorded catalog is valid");
        names.extend(catalog.tools.into_iter().map(|tool| tool.name));
    }
    with_aliases(names)
}

pub fn parse(json: &str) -> Result<Vec<Addition>, String> {
    let file: File = serde_json::from_str(json).map_err(|error| error.to_string())?;
    if file.schema_version != 1 {
        return Err(format!(
            "unsupported schema_version {}",
            file.schema_version
        ));
    }
    Ok(file.additions)
}

/// Rejects a table that shadows a recorded name or alias, repeats a name, names an
/// approval tool or disagrees with the owning library about a tool.
pub fn check(additions: &[Addition], recorded: &[String]) -> Result<(), String> {
    let library = symroom_cli::mcp_tool_definitions();
    let mut seen: Vec<&str> = Vec::new();
    for addition in additions {
        let name = addition.name.as_str();
        if name.is_empty()
            || !name
                .bytes()
                .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'_')
        {
            return Err(format!("invalid tool name {name:?}"));
        }
        if APPROVAL_WORDS.iter().any(|word| name.contains(word)) {
            return Err(format!("{name}: an added tool must not decide approvals"));
        }
        if recorded.iter().any(|recorded| recorded == name) || RECORDED_ALIASES.contains(&name) {
            return Err(format!("{name}: shadows a recorded tool"));
        }
        if seen.contains(&name) {
            return Err(format!("{name}: declared twice"));
        }
        seen.push(name);
        match &addition.definition {
            Definition::Inline {
                description,
                input_schema,
            } => {
                // Inline tools are owned by this crate: a name the journal also
                // serves would be answered by two handlers.
                if library.iter().any(|tool| tool.name == name) {
                    return Err(format!("{name}: the journal serves a tool of this name"));
                }
                if description.trim().is_empty() {
                    return Err(format!("{name}: empty description"));
                }
                if input_schema.get("type") != Some(&json!("object")) {
                    return Err(format!("{name}: the input schema must be an object schema"));
                }
                // Reviewed rule: only tools that change something, behind --allow-write.
                if addition.mode != Mode::Write {
                    return Err(format!("{name}: an inline tool must be declared write"));
                }
            }
            Definition::Symroom => {
                let Some(definition) = library.iter().find(|tool| tool.name == name) else {
                    return Err(format!("{name}: the journal has no such tool"));
                };
                let expected = if definition.mutates {
                    Mode::Write
                } else {
                    Mode::ReadOnly
                };
                if addition.mode != expected {
                    return Err(format!(
                        "{name}: declared {:?} but the journal says {expected:?}",
                        addition.mode
                    ));
                }
            }
        }
    }
    Ok(())
}

/// The reviewed table. A malformed table is a build defect: it panics on first
/// use and the tests fail first.
pub fn declared() -> &'static [Addition] {
    static DECLARED: OnceLock<Vec<Addition>> = OnceLock::new();
    DECLARED.get_or_init(|| {
        let additions = parse(TABLE).expect("tools-additions.json is valid");
        check(&additions, &recorded_names()).expect("tools-additions.json is consistent");
        additions
    })
}

/// Whether the journal library answers calls to `name` (as opposed to a handler of
/// this crate): the routing question of `dispatch_tool_call`.
pub fn is_journal_tool(name: &str) -> bool {
    declared()
        .iter()
        .any(|addition| addition.name == name && addition.definition == Definition::Symroom)
}

fn listed(addition: &Addition, allow_write: bool) -> bool {
    allow_write || addition.mode == Mode::ReadOnly
}

/// Whether `name` is a declared tool callable in this mode.
pub fn admits(name: &str, allow_write: bool) -> bool {
    declared()
        .iter()
        .any(|addition| addition.name == name && listed(addition, allow_write))
}

/// Keys sorted at every level: the recorded catalogs were marshalled by Go.
fn sorted(value: &Value) -> Value {
    match value {
        Value::Object(map) => {
            let mut keys: Vec<&String> = map.keys().collect();
            keys.sort();
            let mut out = Map::new();
            for key in keys {
                out.insert(key.clone(), sorted(&map[key]));
            }
            Value::Object(out)
        }
        Value::Array(items) => Value::Array(items.iter().map(sorted).collect()),
        other => other.clone(),
    }
}

/// One tool in the recorded convention: `readOnlyHint` for reads, `{}` for
/// writes, no `destructiveHint`.
fn render(addition: &Addition) -> Result<String, String> {
    let (description, input_schema) = match &addition.definition {
        Definition::Symroom => {
            let definition = symroom_cli::mcp_tool_definitions()
                .into_iter()
                .find(|tool| tool.name == addition.name)
                .ok_or_else(|| format!("{}: the journal has no such tool", addition.name))?;
            (definition.description, definition.input_schema)
        }
        Definition::Inline {
            description,
            input_schema,
        } => (description.clone(), input_schema.clone()),
    };
    let annotations = match addition.mode {
        Mode::ReadOnly => json!({"readOnlyHint": true}),
        Mode::Write => json!({}),
    };
    let tool = json!({
        "annotations": annotations,
        "description": description,
        "inputSchema": input_schema,
        "name": addition.name,
    });
    serde_json::to_string(&sorted(&tool)).map_err(|error| error.to_string())
}

/// The `tools/list` result text: every byte of the recorded catalog before its
/// closing `]}`, then the tools of `additions` that are listed in this mode.
pub fn compose(
    recorded: &str,
    additions: &[Addition],
    allow_write: bool,
) -> Result<String, String> {
    let body = recorded.trim_end();
    let head = body
        .strip_suffix("]}")
        .ok_or("the recorded catalog does not end with ]}")?;
    let added = additions
        .iter()
        .filter(|addition| listed(addition, allow_write))
        .map(render)
        .collect::<Result<Vec<_>, _>>()?;
    if added.is_empty() {
        return Ok(body.to_owned());
    }
    let separator = if head.ends_with('[') { "" } else { "," };
    Ok(format!("{head}{separator}{}]}}", added.join(",")))
}

/// The catalog `symdesk mcp` serves in this mode.
pub fn tools_list(allow_write: bool) -> Result<String, String> {
    let recorded = if allow_write {
        RECORDED_READ_WRITE
    } else {
        RECORDED_READ_ONLY
    };
    compose(recorded, declared(), allow_write)
}
