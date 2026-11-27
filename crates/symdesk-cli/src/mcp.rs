#![allow(clippy::module_name_repetitions)]

mod additions;
mod args;
mod ingest_tools;
mod paperless_tool;
mod pdf;
#[cfg(test)]
mod pdf_tests;
pub(crate) mod read;
#[cfg(test)]
mod serve_tests;
mod service_tools;
mod strict;
pub(crate) mod write;

use std::{
    io::{self, BufRead, Write},
    path::PathBuf,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
        mpsc,
    },
    thread,
    time::Instant,
};

use crate::search_cli::{self, CliSearchHit};
use serde::{
    Deserialize, Serialize,
    de::{MapAccess, Visitor},
};
use serde_json::{Value, json, value::RawValue};
use symdesk_index::{
    ListedDocument, SearchHit, SearchSource, Sidecar, SourceRegistry, open_for_vault,
};
use symdesk_protocol::mcp_frame;

const PROTOCOL_VERSION: &str = "2024-11-05";
const MAX_MESSAGE_BYTES: usize = 1 << 20;
const PARSE_ERROR: i64 = -32700;
const INVALID_REQUEST: i64 = -32600;
const METHOD_NOT_FOUND: i64 = -32601;
const INVALID_PARAMS: i64 = -32602;
const INTERNAL_ERROR: i64 = -32603;

/// The raw JSON text of a request id: Go decodes numbers as `json.Number`, so
/// the response echoes the token exactly as the client wrote it.
type Id = Box<RawValue>;

fn id_from_text(text: &str) -> Id {
    RawValue::from_string(text.to_owned()).expect("the shared MCP parser emits valid JSON ids")
}

fn null_id() -> Id {
    id_from_text("null")
}

struct ServerConfig {
    version: String,
    vault: Option<String>,
    allow_write: bool,
    pdf_context: symdesk_render::pdfops::Context,
    write_error: Mutex<Option<io::Error>>,
    /// One sidecar connection kept open for the whole session, like Go's
    /// pooled handle. Without a live connection, concurrently dispatched calls
    /// each re-ran WAL setup, migrations and backfill on a database nobody held
    /// open, which on Windows raced into SQLITE_PROTOCOL (#1190).
    sidecar_anchor: Mutex<Option<Sidecar>>,
    /// Where the declared journal tools operate (docs/rust-port/mcp-additions.md).
    room: symroom_cli::McpRoom,
    /// Raised with `pdf_context.cancel()` so a waiting `room_run_wait` stops too.
    cancelled: Arc<AtomicBool>,
}

impl ServerConfig {
    /// Aborts running tools: the PDF operations and journal waits.
    fn cancel_calls(&self) {
        self.pdf_context.cancel();
        self.cancelled.store(true, Ordering::SeqCst);
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum ResponseMode {
    Line,
    Framed,
}

#[derive(Clone)]
struct Request {
    id: Id,
    has_id: bool,
    method: String,
    raw_arguments: Option<String>,
    raw_params: Option<String>,
}

#[derive(Default)]
struct OrderedFields<T = Value>(Vec<(String, T)>);

impl<'de, T: Deserialize<'de>> Deserialize<'de> for OrderedFields<T> {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: serde::Deserializer<'de>,
    {
        struct OrderedFieldsVisitor<T>(std::marker::PhantomData<T>);

        impl<'de, T: Deserialize<'de>> Visitor<'de> for OrderedFieldsVisitor<T> {
            type Value = OrderedFields<T>;

            fn expecting(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                formatter.write_str("an object of ordered string arguments")
            }

            fn visit_map<M>(self, mut map: M) -> Result<Self::Value, M::Error>
            where
                M: MapAccess<'de>,
            {
                let mut fields = Vec::new();
                while let Some(key) = map.next_key::<String>()? {
                    fields.push((key, map.next_value::<T>()?));
                }
                Ok(OrderedFields(fields))
            }
        }

        deserializer.deserialize_map(OrderedFieldsVisitor(std::marker::PhantomData))
    }
}

#[derive(Serialize)]
struct RpcResponse {
    jsonrpc: &'static str,
    id: Id,
    #[serde(skip_serializing_if = "Option::is_none")]
    result: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<RpcError>,
}

#[derive(Serialize)]
struct RpcError {
    code: i64,
    message: String,
}

#[derive(Serialize)]
struct McpLsEntry {
    path: String,
    title: String,
    #[serde(rename = "type", skip_serializing_if = "String::is_empty")]
    document_type: String,
    modified: String,
}

#[derive(Serialize)]
struct McpSearchResponse {
    results: Vec<CliSearchHit>,
    #[serde(skip_serializing_if = "Option::is_none")]
    hint: Option<&'static str>,
}

#[derive(Debug)]
enum ReadFailure {
    Parse { mode: ResponseMode, message: String },
    InvalidRequest { mode: ResponseMode },
    Fatal(io::Error),
}

enum TransportEvent {
    Read(Result<Option<(Request, ResponseMode)>, ReadFailure>),
    WriteFailed,
}

impl ServerConfig {
    fn record_write_error(&self, error: &io::Error, events: &mpsc::SyncSender<TransportEvent>) {
        self.cancel_calls();
        let mut first = self.write_error.lock().unwrap_or_else(|e| e.into_inner());
        if first.is_none() {
            *first = Some(io::Error::new(error.kind(), error.to_string()));
        }
        // Do not block a handler behind the single buffered read. Either event
        // wakes the server, which checks write_error before another dispatch.
        let _ = events.try_send(TransportEvent::WriteFailed);
    }
}

/// Runs the MCP server on stdin/stdout, read-only unless explicitly opted in.
///
/// Only protocol frames are written to stdout. Diagnostics and transport
/// failures are returned to the caller so the CLI can write them to stderr.
pub fn serve(vault: Option<String>, allow_write: bool) -> io::Result<()> {
    let vault = vault.or_else(|| symdesk_core::env_alias::var("SYMDESK_VAULT").ok());
    let reader = io::BufReader::new(io::stdin());
    #[cfg(unix)]
    let writer = {
        use std::os::fd::AsFd;
        // Stdout deliberately suppresses EBADF. Protocol transport must retain
        // that error so it can cancel in-flight tools, not report silent success.
        // Go ends the process with SIGPIPE when this descriptor's reader is gone.
        crate::lifecycle::SigpipeWriter(std::fs::File::from(
            io::stdout().as_fd().try_clone_to_owned()?,
        ))
    };
    #[cfg(not(unix))]
    let writer = io::stdout();
    // SIGINT and SIGTERM stop the OCR children (each leads a process group of its
    // own, which a terminal's Ctrl-C does not reach), cancel the calls and end the
    // process with the status of death by that signal.
    let cancelled = Arc::new(AtomicBool::new(false));
    #[cfg(unix)]
    crate::lifecycle::stop_ocr_on_shutdown({
        let cancelled = Arc::clone(&cancelled);
        move || cancelled.store(true, Ordering::SeqCst)
    })?;
    let (_writer, result) = serve_io_with(reader, writer, vault, allow_write, cancelled);
    // A signal that arrives while the server ends by itself (stdin EOF, a transport
    // error) still ends the process by the signal.
    #[cfg(unix)]
    crate::lifecycle::exit_if_shutdown_requested();
    result
}

#[cfg(test)]
fn serve_io<R, W>(
    reader: R,
    writer: W,
    vault: Option<String>,
    allow_write: bool,
) -> (W, io::Result<()>)
where
    R: BufRead + Send + 'static,
    W: Write + Send + 'static,
{
    serve_io_with(
        reader,
        writer,
        vault,
        allow_write,
        Arc::new(AtomicBool::new(false)),
    )
}

/// `serve_io` with the flag that cancels the running calls: `serve` raises it on
/// a shutdown signal.
fn serve_io_with<R, W>(
    reader: R,
    writer: W,
    vault: Option<String>,
    allow_write: bool,
    cancelled: Arc<AtomicBool>,
) -> (W, io::Result<()>)
where
    R: BufRead + Send + 'static,
    W: Write + Send + 'static,
{
    let output = Arc::new(Mutex::new(writer));
    let config = Arc::new(ServerConfig {
        version: super::VERSION.to_owned(),
        vault,
        allow_write,
        pdf_context: symdesk_render::pdfops::Context::default(),
        write_error: Mutex::new(None),
        sidecar_anchor: Mutex::new(None),
        room: symroom_cli::McpRoom::from_environment(),
        cancelled,
    });
    let mut calls = Vec::new();
    let mut terminal_error = None;

    // Like Go ServeIO, a failed writer must wake the server even when the
    // input blocks. Bound read-ahead to one message. A generic non-closable
    // reader may remain blocked after abort, but owns no writer or PDF context.
    let (events, incoming) = mpsc::sync_channel(1);
    let reads = events.clone();
    let input = thread::spawn(move || {
        let mut reader = reader;
        loop {
            let next = read_request(&mut reader);
            let done = matches!(&next, Ok(None) | Err(ReadFailure::Fatal(_)));
            if reads.send(TransportEvent::Read(next)).is_err() || done {
                break;
            }
        }
    });
    let mut input_finished = false;

    while let Ok(event) = incoming.recv() {
        if config
            .write_error
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .is_some()
        {
            break;
        }
        let TransportEvent::Read(next) = event else {
            break;
        };
        match next {
            Ok(None) => {
                input_finished = true;
                break;
            }
            Ok(Some((request, mode))) => {
                if request.method == "tools/call" {
                    let output = Arc::clone(&output);
                    let config = Arc::clone(&config);
                    let events = events.clone();
                    calls.push((
                        mode,
                        request.has_id.then(|| request.id.clone()),
                        thread::spawn(move || {
                            let result = dispatch(&request, mode, &config, &output);
                            if let Err(error) = &result {
                                config.record_write_error(error, &events);
                            }
                            result
                        }),
                    ));
                } else if let Err(error) = dispatch(&request, mode, &config, &output) {
                    config.record_write_error(&error, &events);
                    terminal_error = Some(error);
                    break;
                }
            }
            Err(ReadFailure::Parse { mode, message }) => {
                if let Err(error) = join_calls(&mut calls, &output, &config) {
                    terminal_error = Some(error);
                    break;
                }
                if let Err(error) = send_error(
                    &output,
                    mode,
                    null_id(),
                    PARSE_ERROR,
                    format!("Parse error: {message}"),
                ) {
                    config.record_write_error(&error, &events);
                    terminal_error = Some(error);
                    break;
                }
            }
            Err(ReadFailure::InvalidRequest { mode }) => {
                if let Err(error) = join_calls(&mut calls, &output, &config) {
                    terminal_error = Some(error);
                    break;
                }
                if let Err(error) = send_error(
                    &output,
                    mode,
                    null_id(),
                    INVALID_REQUEST,
                    "Invalid Request".to_owned(),
                ) {
                    config.record_write_error(&error, &events);
                    terminal_error = Some(error);
                    break;
                }
            }
            Err(ReadFailure::Fatal(error)) => {
                config.cancel_calls();
                input_finished = true;
                // Go: fmt.Errorf("mcpserver: read error: %w", err).
                terminal_error = Some(io::Error::new(
                    error.kind(),
                    format!("mcpserver: read error: {error}"),
                ));
                break;
            }
        }
    }

    // Clean EOF drains without cancellation. Fatal reads cancel before this
    // join; worker write failures cancel immediately, including during drain.
    let drain = join_calls(&mut calls, &output, &config);
    config.cancel_calls();
    drop(incoming);
    if input_finished {
        let _ = input.join();
    }
    let write_error = config
        .write_error
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .take();
    let result = write_error.or(terminal_error).map_or(drain, Err);
    match Arc::try_unwrap(output) {
        Ok(mutex) => (
            mutex
                .into_inner()
                .unwrap_or_else(|poisoned| poisoned.into_inner()),
            result,
        ),
        Err(_) => panic!("MCP output still has active references after joining handlers"),
    }
}

type PendingCall = (ResponseMode, Option<Id>, thread::JoinHandle<io::Result<()>>);

fn join_calls<W>(
    calls: &mut Vec<PendingCall>,
    output: &Arc<Mutex<W>>,
    config: &Arc<ServerConfig>,
) -> io::Result<()>
where
    W: Write + Send + 'static,
{
    let mut first_error = None;
    for (mode, id, call) in calls.drain(..) {
        let result = match call.join() {
            Ok(result) => result,
            Err(_) => match id {
                Some(id) => send_error(
                    output,
                    mode,
                    id,
                    INTERNAL_ERROR,
                    "Internal error: handler panicked".to_owned(),
                ),
                None => Ok(()),
            },
        };
        if let Err(error) = result {
            config.cancel_calls();
            first_error.get_or_insert(error);
        }
    }
    first_error.map_or(Ok(()), Err)
}

fn dispatch<W>(
    request: &Request,
    mode: ResponseMode,
    config: &ServerConfig,
    output: &Arc<Mutex<W>>,
) -> io::Result<()>
where
    W: Write + Send + 'static,
{
    // Only tools/call has side effects. Dispatch it even without an id;
    // dispatch_tool_call suppresses its success and error responses.
    if !request.has_id && request.method != "tools/call" {
        return Ok(());
    }

    match request.method.as_str() {
        "initialize" => send_result(
            output,
            mode,
            request.id.clone(),
            // Go marshals this map with sorted keys.
            json!({
                "capabilities": {"tools": {}},
                "protocolVersion": PROTOCOL_VERSION,
                "serverInfo": {"name": crate::program().name(), "version": config.version},
            }),
        ),
        "ping" => send_result(output, mode, request.id.clone(), json!({})),
        "tools/list" => send_tools_list(output, mode, request.id.clone(), config.allow_write),
        "tools/call" => dispatch_tool_call(request, mode, config, output),
        method => send_error(
            output,
            mode,
            request.id.clone(),
            METHOD_NOT_FOUND,
            format!("Method not found: {method}"),
        ),
    }
}

/// Whether a tool of the Go-recorded catalog (alias or canonical) is callable in
/// this mode.
fn recorded_tool_admitted(name: &str, config: &ServerConfig) -> bool {
    recorded_name_admitted(name, config.allow_write)
}

fn recorded_name_admitted(name: &str, allow_write: bool) -> bool {
    matches!(
        name,
        "desk_status" | "desk_ls" | "desk_search" | "desk_ask" | "search_documents"
    ) || read::supports(name)
        || service_tools::supports(name, allow_write)
        || ingest_tools::canonical(name)
            .is_some_and(|tool| allow_write || !ingest_tools::is_write(tool))
        || (allow_write && (pdf::canonical_name(name).is_some() || write::supports(name)))
}

fn dispatch_tool_call<W>(
    request: &Request,
    mode: ResponseMode,
    config: &ServerConfig,
    output: &Arc<Mutex<W>>,
) -> io::Result<()>
where
    W: Write + Send + 'static,
{
    let name = match tool_name(request) {
        Ok(name) => name,
        Err(error) => {
            if !request.has_id {
                return Ok(());
            }
            return send_error(
                output,
                mode,
                request.id.clone(),
                INVALID_PARAMS,
                format!("Invalid params: {error}"),
            );
        }
    };
    let name = name.as_str();
    let recorded = recorded_tool_admitted(name, config);
    if !recorded && !additions::admits(name, config.allow_write) {
        if !request.has_id {
            return Ok(());
        }
        return send_error(
            output,
            mode,
            request.id.clone(),
            METHOD_NOT_FOUND,
            format!("Unknown tool: {name}"),
        );
    }

    // Declared additions are answered by their owner: the journal tools by their
    // own library, the inline ones by a handler of this crate (below). A recorded
    // name never reaches this branch because the table cannot shadow one.
    if !recorded && additions::is_journal_tool(name) {
        let outcome = symroom_cli::call_mcp_tool(
            &config.room,
            name,
            request.raw_arguments.as_deref(),
            &config.cancelled,
            Instant::now(),
        );
        if !request.has_id {
            return Ok(());
        }
        return match outcome {
            Some(symroom_cli::McpRoomOutcome::Text(text)) => {
                send_tool_result(output, mode, request.id.clone(), Value::String(text), false)
            }
            Some(symroom_cli::McpRoomOutcome::ToolError(message)) => send_tool_result(
                output,
                mode,
                request.id.clone(),
                Value::String(message),
                true,
            ),
            Some(symroom_cli::McpRoomOutcome::Internal) | None => send_error(
                output,
                mode,
                request.id.clone(),
                INTERNAL_ERROR,
                "Internal error: handler panicked".to_owned(),
            ),
        };
    }

    let result = if recorded {
        call_tool(name, request.raw_arguments.as_deref(), config)
    } else {
        match call_inline_addition(name, request.raw_arguments.as_deref(), config) {
            Some(result) => result,
            // Admitted by the table but served by no handler here: an unknown tool,
            // like every other unknown name.
            None => {
                if !request.has_id {
                    return Ok(());
                }
                return send_error(
                    output,
                    mode,
                    request.id.clone(),
                    METHOD_NOT_FOUND,
                    format!("Unknown tool: {name}"),
                );
            }
        }
    };
    if !request.has_id {
        return Ok(());
    }
    match result {
        Ok(value) => send_tool_result(output, mode, request.id.clone(), value, false),
        Err(message) => send_tool_result(
            output,
            mode,
            request.id.clone(),
            Value::String(message),
            true,
        ),
    }
}

/// The declared additions whose definition is inline (`assets/tools-additions.json`).
/// `None` when no handler of this crate serves `name`.
fn call_inline_addition(
    name: &str,
    raw_arguments: Option<&str>,
    config: &ServerConfig,
) -> Option<Result<Value, String>> {
    match name {
        paperless_tool::NAME => Some(paperless_tool::call(raw_arguments, config)),
        _ => None,
    }
}

fn call_tool(
    name: &str,
    raw_arguments: Option<&str>,
    config: &ServerConfig,
) -> Result<Value, String> {
    match name {
        "desk_status" => Ok(json!({
            "capabilities": if config.allow_write { "read_write" } else { "read_only" },
            "vault": config.vault.clone().unwrap_or_default(),
            "version": config.version,
        })),
        "desk_ls" => {
            let args = go_string_fields(
                raw_arguments,
                &["dir"],
                r#"struct { Dir string "json:\"dir\"" }"#,
            )?;
            let dir = &args[0];
            let (vault, mut sidecar) = open_sidecar(config)?;
            let mut files = sidecar
                .list_files(&vault, dir)
                .map_err(|error| error.to_string())?;
            if files.is_empty() {
                sidecar
                    .refresh_index(&vault)
                    .map_err(|error| error.to_string())?;
                files = sidecar
                    .list_files(&vault, dir)
                    .map_err(|error| error.to_string())?;
            }
            if files.is_empty() {
                return Ok(Value::String("null".to_owned()));
            }
            Ok(Value::String(
                serde_json::to_string(
                    &files
                        .iter()
                        .map(|file| list_entry(&vault, file))
                        .collect::<Vec<_>>(),
                )
                .map_err(|error| error.to_string())?,
            ))
        }
        "desk_search" | "search_documents" => {
            let (query, _) = go_string_arguments(raw_arguments, false)?;
            if query.is_empty() {
                return Err("query is required".to_owned());
            }
            let (vault, sidecar) = open_sidecar(config)?;
            let sources = SourceRegistry::open(&vault)
                .and_then(|registry| registry.list())
                .map_err(|error| error.to_string())?;
            let response = if query.trim().is_empty() {
                McpSearchResponse {
                    results: Vec::new(),
                    hint: None,
                }
            } else {
                match search_cli::hybrid_search(&vault, &query, &sources, &sidecar)? {
                    Some(results) => McpSearchResponse {
                        results,
                        hint: None,
                    },
                    None => {
                        let response = sidecar
                            .search_plan(&vault, &query)
                            .map_err(|error| error.to_string())?;
                        McpSearchResponse {
                            results: response
                                .results
                                .iter()
                                .map(|hit| search_entry(&vault, hit, &sources))
                                .collect(),
                            hint: response.hint,
                        }
                    }
                }
            };
            Ok(Value::String(
                serde_json::to_string(&response).map_err(|error| error.to_string())?,
            ))
        }
        "desk_ask" => {
            let (query, notebook) = go_string_arguments(raw_arguments, true)?;
            if query.is_empty() {
                return Err("query is required".to_owned());
            }
            let ai_config = crate::ai_cli::load_config()?;
            let (vault, sidecar) = open_sidecar(config)?;
            let sources = if notebook.is_empty() {
                SourceRegistry::open(&vault)
                    .and_then(|registry| registry.list())
                    .map_err(|error| error.to_string())?
            } else {
                Vec::new()
            };
            let hits = crate::ai_cli::search_for_ask(
                &vault,
                &query,
                (!notebook.is_empty()).then_some(notebook.as_str()),
                &sources,
                &sidecar,
            )?;
            let docs = hits
                .iter()
                .map(|hit| symdesk_service::ai::Doc {
                    path: crate::ai_cli::ask_display_path(&vault, &hit.path, &sources),
                    title: hit.title.clone(),
                    snippet: hit.snippet.clone(),
                })
                .collect::<Vec<_>>();
            let answer = crate::ai_cli::ask_chunks(&ai_config, &query, &docs).concat();
            Ok(json!({"answer": answer}))
        }
        _ if config.allow_write && write::supports(name) => {
            write::call(name, raw_arguments, config)
        }
        _ if read::supports(name) => read::call(name, raw_arguments, config),
        _ if service_tools::supports(name, config.allow_write) => {
            service_tools::call(name, raw_arguments, config)
        }
        _ if ingest_tools::canonical(name)
            .is_some_and(|tool| config.allow_write || !ingest_tools::is_write(tool)) =>
        {
            ingest_tools::call(name, raw_arguments, config)
        }
        _ if config.allow_write && pdf::canonical_name(name).is_some() => {
            pdf::call(name, raw_arguments, config)
        }
        _ => Err(format!("Unknown tool: {name}")),
    }
}

pub(crate) fn results_root(vault: &std::path::Path) -> Result<PathBuf, String> {
    read::results_root(vault)
}

/// The read-only catalog the agentic loop hands to the model (Go
/// `registry.Enabled(false)`): the same entries `tools/list` serves.
pub(crate) fn agent_catalog() -> Vec<symdesk_service::agent::AgentTool> {
    #[derive(Deserialize)]
    struct Catalog {
        tools: Vec<Entry>,
    }
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Entry {
        name: String,
        description: String,
        input_schema: Box<RawValue>,
        annotations: Annotations,
    }
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Annotations {
        #[serde(default)]
        read_only_hint: bool,
    }
    let catalog: Catalog = serde_json::from_str(include_str!("mcp/assets/tools-read-only.json"))
        .expect("embedded read-only catalog is valid");
    catalog
        .tools
        .into_iter()
        .map(|entry| symdesk_service::agent::AgentTool {
            name: entry.name,
            description: entry.description,
            input_schema: entry.input_schema.get().to_owned(),
            read_only: entry.annotations.read_only_hint,
        })
        .collect()
}

/// Read-only tool execution for the agentic loop. Each call is the same code
/// path an MCP `tools/call` takes, without the transport.
pub(crate) struct AgentToolRunner {
    config: ServerConfig,
}

impl AgentToolRunner {
    pub(crate) fn new(vault: &std::path::Path) -> Self {
        Self {
            config: ServerConfig {
                version: super::VERSION.to_owned(),
                vault: Some(vault.to_string_lossy().into_owned()),
                allow_write: false,
                pdf_context: symdesk_render::pdfops::Context::default(),
                write_error: Mutex::new(None),
                sidecar_anchor: Mutex::new(None),
                room: symroom_cli::McpRoom::from_environment(),
                cancelled: Arc::new(AtomicBool::new(false)),
            },
        }
    }

    /// The text `executeTool` hands the model: a string result verbatim,
    /// anything else as Go-escaped JSON.
    pub(crate) fn call(&self, name: &str, raw_arguments: &str) -> Result<String, String> {
        // Over MCP the transport rejects malformed JSON before a handler runs;
        // the loop hands the model's raw arguments straight to the handler, whose
        // first step (`json.Unmarshal`) reports the syntax error.
        let syntax_error = symdesk_core::gofmt::json_syntax_error(raw_arguments);
        if !syntax_error.is_empty() {
            return Err(syntax_error);
        }
        let value = call_tool(name, Some(raw_arguments), &self.config)?;
        Ok(value.as_str().map_or_else(
            || super::go_escape_json(serde_json::to_string(&value).unwrap_or_default()),
            str::to_owned,
        ))
    }
}

// Match the shared Go tools/call parameter decoder before tool admission.
// Duplicate/null names and malformed _meta must not bypass that boundary.
fn tool_name(request: &Request) -> Result<String, String> {
    let raw = request
        .raw_params
        .as_deref()
        .ok_or_else(|| "unexpected end of JSON input".to_owned())?;
    if !raw.starts_with('{') {
        return Err(r#"json: cannot unmarshal array into Go value of type struct { Name string "json:\"name\""; Arguments json.RawMessage "json:\"arguments\""; Meta map[string]interface {} "json:\"_meta,omitempty\"" }"#.into());
    }
    let fields = go_raw_fields(raw)?;
    let mut name = String::new();
    for (key, value) in fields.0 {
        let is_name = symdesk_vault::dataset::go_equal_fold(&key, "name");
        let is_meta = symdesk_vault::dataset::go_equal_fold(&key, "_meta");
        let raw = value.get();
        if (!is_name && !is_meta) || raw == "null" {
            continue;
        }
        if is_name && raw.starts_with('"') {
            name = serde_json::from_str(raw).map_err(|error| error.to_string())?;
        } else if is_meta && raw.starts_with('{') {
            validate_meta_numbers(raw)?;
        } else {
            let value_type = go_json_type(raw);
            let (field, target) = if is_name {
                ("name", "string")
            } else {
                ("_meta", "map[string]interface {}")
            };
            return Err(format!(
                "json: cannot unmarshal {value_type} into Go struct field .{field} of type {target}"
            ));
        }
    }
    Ok(name)
}

fn go_json_type(raw: &str) -> &str {
    match raw.as_bytes().first() {
        Some(b'"') => "string",
        Some(b'[') => "array",
        Some(b'{') => "object",
        Some(b't' | b'f') => "bool",
        Some(b'n') => "null",
        _ => "number",
    }
}

// Go encoding/json accepts lone UTF-16 surrogates as U+FFFD, including keys.
// Normalize only those escapes, before serde's typed string decoding. Keep
// numbers raw, preserve escaped backslashes/pairs, and bound nesting without
// recursive Value construction (Go's scanner limit is 10,000 containers).
fn go_json_text(data: &[u8]) -> Result<Vec<u8>, String> {
    let mut bytes = data.to_vec();
    let mut quoted = false;
    let mut depth = 0_usize;
    let mut index = 0;
    while index < bytes.len() {
        match bytes[index] {
            b'\\' if quoted => {
                let hex = |at: usize| -> Option<u16> {
                    if bytes.get(at..at + 2)? != b"\\u" {
                        return None;
                    }
                    u16::from_str_radix(std::str::from_utf8(bytes.get(at + 2..at + 6)?).ok()?, 16)
                        .ok()
                };
                if let Some(first) = hex(index) {
                    if (0xd800..=0xdbff).contains(&first)
                        && hex(index + 6).is_some_and(|next| (0xdc00..=0xdfff).contains(&next))
                    {
                        index += 12;
                        continue;
                    }
                    if (0xd800..=0xdfff).contains(&first) {
                        bytes[index..index + 6].copy_from_slice(b"\\ufffd");
                    }
                    index += 6;
                } else {
                    index += 2;
                }
                continue;
            }
            b'"' => quoted = !quoted,
            b'[' | b'{' if !quoted => {
                depth += 1;
                if depth > 10_000 {
                    return Err(format!(
                        "invalid character '{}' exceeded max depth",
                        char::from(bytes[index])
                    ));
                }
            }
            b']' | b'}' if !quoted => depth = depth.saturating_sub(1),
            _ => {}
        }
        index += 1;
    }
    Ok(bytes)
}

fn go_raw_fields(raw: &str) -> Result<OrderedFields<Box<RawValue>>, String> {
    let bytes = go_json_text(raw.as_bytes())?;
    serde_json::from_slice(&bytes).map_err(|error| error.to_string())
}

// _meta is map[string]any in Go, unlike arguments (RawMessage). Its numeric
// leaves must fit float64, even in unknown nested fields or duplicate keys.
// The JSON grammar has already been checked; scan leaves in source order with
// constant stack space, never converting ignored tool arguments to Value.
fn validate_meta_numbers(raw: &str) -> Result<(), String> {
    let bytes = raw.as_bytes();
    let mut quoted = false;
    let mut index = 0;
    while index < bytes.len() {
        match bytes[index] {
            b'\\' if quoted => {
                index += 2;
                continue;
            }
            b'"' => quoted = !quoted,
            b'-' | b'0'..=b'9' if !quoted => {
                let start = index;
                while index < bytes.len()
                    && matches!(bytes[index], b'0'..=b'9' | b'-' | b'+' | b'.' | b'e' | b'E')
                {
                    index += 1;
                }
                let token = &raw[start..index];
                if !token.parse::<f64>().is_ok_and(f64::is_finite) {
                    return Err(format!(
                        "json: cannot unmarshal number {token} into Go struct field ._meta of type float64"
                    ));
                }
                continue;
            }
            _ => {}
        }
        index += 1;
    }
    Ok(())
}

fn go_string_arguments(
    raw_arguments: Option<&str>,
    include_notebook: bool,
) -> Result<(String, String), String> {
    let (names, target): (&[&str], &str) = if include_notebook {
        (
            &["query", "notebook"],
            r#"struct { Query string "json:\"query\""; Notebook string "json:\"notebook\"" }"#,
        )
    } else {
        (&["query"], r#"struct { Query string "json:\"query\"" }"#)
    };
    let mut values = go_string_fields(raw_arguments, names, target)?.into_iter();
    Ok((
        values.next().unwrap_or_default(),
        values.next().unwrap_or_default(),
    ))
}

fn go_string_fields(
    raw: Option<&str>,
    names: &[&str],
    target: &str,
) -> Result<Vec<String>, String> {
    let raw = raw.ok_or_else(|| "unexpected end of JSON input".to_owned())?;
    let mut values = vec![String::new(); names.len()];
    if raw == "null" {
        return Ok(values);
    }
    if !raw.starts_with('{') {
        return Err(format!(
            "json: cannot unmarshal {} into Go value of type {target}",
            go_json_type(raw)
        ));
    }
    // Unknown values remain RawMessage: their depth/numeric representation
    // must not overwrite an earlier typed-field error with missing arguments.
    for (key, value) in go_raw_fields(raw)?.0 {
        let Some(index) = names
            .iter()
            .position(|name| symdesk_vault::dataset::go_equal_fold(&key, name))
        else {
            continue;
        };
        let raw = value.get();
        if raw == "null" {
            continue;
        }
        if !raw.starts_with('"') {
            return Err(go_string_field_type_error(go_json_type(raw), names[index]));
        }
        values[index] = serde_json::from_str(raw).map_err(|error| error.to_string())?;
    }
    Ok(values)
}

fn go_string_field_type_error(value_type: &str, field: &str) -> String {
    format!("json: cannot unmarshal {value_type} into Go struct field .{field} of type string")
}

fn open_sidecar(config: &ServerConfig) -> Result<(PathBuf, Sidecar), String> {
    let vault = super::resolve_vault(config.vault.as_deref()).map_err(|error| {
        if error == "vault path not configured (use --vault, SYMDESK_VAULT env, or config file)" {
            "vault path not configured (use flag or SYMDESK_VAULT env)".to_owned()
        } else {
            error
        }
    })?;
    {
        // The first call sets the database up once and keeps that connection;
        // later calls block here only until it exists. Calls still run
        // concurrently with their own connections afterwards.
        let mut anchor = config
            .sidecar_anchor
            .lock()
            .map_err(|_| "sidecar anchor lock poisoned".to_owned())?;
        if anchor.is_none() {
            *anchor = Some(open_for_vault(&vault).map_err(|error| error.to_string())?);
        }
    }
    let sidecar = open_for_vault(&vault).map_err(|error| error.to_string())?;
    Ok((vault, sidecar))
}

fn list_entry(root: &std::path::Path, file: &ListedDocument) -> McpLsEntry {
    McpLsEntry {
        // Go's MCP Ls returns filepath.Rel, i.e. native separators.
        path: super::native_relative_path(root, &file.path),
        title: file.title.clone(),
        document_type: file.document_type.clone(),
        modified: file.modified_at.clone(),
    }
}

fn search_entry(root: &std::path::Path, hit: &SearchHit, sources: &[SearchSource]) -> CliSearchHit {
    let external = sources
        .iter()
        .any(|source| std::path::Path::new(&hit.path).starts_with(&source.path));
    CliSearchHit {
        path: if external {
            hit.path.clone()
        } else {
            super::relative_path(root, &hit.path)
        },
        title: hit.title.clone(),
        snippet: hit.snippet.clone(),
        score: 0.0,
        anchor: None,
        metadata_matches: Vec::new(),
        source_type: external.then_some("external"),
        read_only: external,
    }
}

// These crate-local assets are recorded from the real Go stdio process by
// TestMCPSurfaceProcessPortFixture. Keep RawMessage schema key order intact;
// serializing through Value would change the observable tools/list bytes.
fn send_tools_list<W: Write + Send + 'static>(
    output: &Arc<Mutex<W>>,
    mode: ResponseMode,
    id: Id,
    allow_write: bool,
) -> io::Result<()> {
    #[derive(Serialize)]
    struct Response {
        jsonrpc: &'static str,
        id: Id,
        result: Box<RawValue>,
    }
    // The recorded catalog bytes plus the declared additions behind them.
    let catalog = additions::tools_list(allow_write).map_err(io::Error::other)?;
    let response = Response {
        jsonrpc: "2.0",
        id,
        result: RawValue::from_string(catalog).map_err(io::Error::other)?,
    };
    let data = super::go_escape_json(serde_json::to_string(&response).map_err(io::Error::other)?);
    write_data(output, mode, data.as_bytes())
}

fn send_result<W>(
    output: &Arc<Mutex<W>>,
    mode: ResponseMode,
    id: Id,
    result: Value,
) -> io::Result<()>
where
    W: Write + Send + 'static,
{
    write_response(
        output,
        mode,
        RpcResponse {
            jsonrpc: "2.0",
            id,
            result: Some(result),
            error: None,
        },
    )
}

fn send_tool_result<W>(
    output: &Arc<Mutex<W>>,
    mode: ResponseMode,
    id: Id,
    value: Value,
    is_error: bool,
) -> io::Result<()>
where
    W: Write + Send + 'static,
{
    let text = value.as_str().map_or_else(
        || super::go_escape_json(serde_json::to_string(&value).unwrap_or_default()),
        str::to_owned,
    );
    send_result(
        output,
        mode,
        id,
        // Key order is written in Go's sorted map order so the bytes do not
        // depend on whether serde_json's `preserve_order` is unified on.
        json!({
            "content": [{"text": text, "type": "text"}],
            "isError": is_error,
        }),
    )
}

fn send_error<W>(
    output: &Arc<Mutex<W>>,
    mode: ResponseMode,
    id: Id,
    code: i64,
    message: String,
) -> io::Result<()>
where
    W: Write + Send + 'static,
{
    write_response(
        output,
        mode,
        RpcResponse {
            jsonrpc: "2.0",
            id,
            result: None,
            error: Some(RpcError { code, message }),
        },
    )
}

fn write_response<W>(
    output: &Arc<Mutex<W>>,
    mode: ResponseMode,
    response: RpcResponse,
) -> io::Result<()>
where
    W: Write + Send + 'static,
{
    let data = super::go_escape_json(serde_json::to_string(&response).map_err(io::Error::other)?)
        .into_bytes();
    write_data(output, mode, &data)
}

fn write_data<W: Write + Send + 'static>(
    output: &Arc<Mutex<W>>,
    mode: ResponseMode,
    data: &[u8],
) -> io::Result<()> {
    if data.len() > MAX_MESSAGE_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("MCP response exceeds {MAX_MESSAGE_BYTES} bytes"),
        ));
    }
    let mut writer = output
        .lock()
        .map_err(|_| io::Error::other("MCP output lock poisoned"))?;
    match mode {
        ResponseMode::Line => {
            writer.write_all(data)?;
            writer.write_all(b"\n")?;
        }
        ResponseMode::Framed => {
            write!(writer, "Content-Length: {}\r\n\r\n", data.len())?;
            writer.write_all(data)?;
        }
    }
    writer.flush()
}

impl From<mcp_frame::Mode> for ResponseMode {
    fn from(mode: mcp_frame::Mode) -> Self {
        match mode {
            mcp_frame::Mode::Line => Self::Line,
            mcp_frame::Mode::Framed => Self::Framed,
        }
    }
}

/// One request off the wire, through the shared Go-faithful transport port
/// (`symdesk_protocol::mcp_frame`).
fn read_request<R: BufRead>(
    reader: &mut R,
) -> Result<Option<(Request, ResponseMode)>, ReadFailure> {
    match mcp_frame::read_request(reader) {
        Ok(None) => Ok(None),
        Ok(Some((request, mode))) => {
            let raw_arguments = request
                .params
                .as_deref()
                .and_then(raw_arguments_from_params);
            Ok(Some((
                Request {
                    id: id_from_text(&request.id),
                    has_id: request.has_id,
                    method: request.method,
                    raw_arguments,
                    raw_params: request.params,
                },
                mode.into(),
            )))
        }
        Err(mcp_frame::ReadError::Parse(message, mode)) => Err(ReadFailure::Parse {
            mode: mode.into(),
            message,
        }),
        Err(mcp_frame::ReadError::InvalidRequest(mode)) => {
            Err(ReadFailure::InvalidRequest { mode: mode.into() })
        }
        Err(mcp_frame::ReadError::Fatal(error)) => Err(ReadFailure::Fatal(error)),
    }
}

fn raw_arguments_from_params(params: &str) -> Option<String> {
    let params: OrderedFields<Box<RawValue>> = serde_json::from_str(params).ok()?;
    params
        .0
        .into_iter()
        .rev()
        .find(|(key, _)| symdesk_vault::dataset::go_equal_fold(key, "arguments"))
        .map(|(_, raw)| raw.get().to_owned())
}

#[cfg(test)]
mod tests {
    use std::io::Cursor;

    use super::*;

    /// A declared addition can never shadow a name the recorded dispatch
    /// accepts: every such name is a catalog name or listed in
    /// `additions::RECORDED_ALIASES`, which `additions::check` rejects.
    #[test]
    fn every_recorded_dispatch_name_is_protected_from_additions() {
        for alias in additions::RECORDED_ALIASES {
            assert!(recorded_name_admitted(alias, true), "{alias}");
        }
        let taken = additions::recorded_names();
        let sources = [
            include_str!("mcp.rs"),
            include_str!("mcp/read.rs"),
            include_str!("mcp/read/extra.rs"),
            include_str!("mcp/service_tools.rs"),
            include_str!("mcp/ingest_tools.rs"),
            include_str!("mcp/pdf.rs"),
            include_str!("mcp/write.rs"),
        ];
        let mut admitted = 0;
        for source in sources {
            // Odd segments between double quotes are string literals.
            for literal in source.split('"').skip(1).step_by(2) {
                let tool_shaped = !literal.is_empty()
                    && literal.bytes().all(|b| b.is_ascii_lowercase() || b == b'_');
                if tool_shaped && recorded_name_admitted(literal, true) {
                    admitted += 1;
                    assert!(
                        taken.iter().any(|name| name == literal),
                        "dispatch accepts {literal:?}: list it in additions::RECORDED_ALIASES"
                    );
                }
            }
        }
        assert!(
            admitted > 40,
            "the scan found only {admitted} admitted names"
        );
    }

    fn run(input: &[u8]) -> String {
        let (output, result) = serve_io(
            Cursor::new(input.to_vec()),
            Vec::new(),
            Some("/tmp/rust006-vault".to_owned()),
            false,
        );
        result.expect("server should finish cleanly");
        String::from_utf8(output).expect("responses are UTF-8")
    }

    #[test]
    fn line_initialize_and_tools_list_match_representative_contract() {
        let output = run(br#"{"jsonrpc":"2.0","id":1,"method":"initialize"}
{"jsonrpc":"2.0","id":2,"method":"tools/list"}
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"desk_status","arguments":{}}}
"#);
        let responses: Vec<Value> = output
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect();
        assert_eq!(responses.len(), 3);
        // The embedded JSON is text, so outer JSON comparison cannot ignore
        // its key order. Go marshals this status map in sorted-key order.
        assert_eq!(
            responses[2]["result"]["content"][0]["text"],
            format!(
                r#"{{"capabilities":"read_only","vault":"/tmp/rust006-vault","version":"{}"}}"#,
                super::super::VERSION
            )
        );
        assert_eq!(responses[0]["result"]["protocolVersion"], PROTOCOL_VERSION);
        assert_eq!(
            responses[0]["result"]["serverInfo"],
            json!({"name":"symdesk","version":super::super::VERSION})
        );
        let tools = responses[1]["result"]["tools"].as_array().unwrap();
        // The 29 recorded read-only tools, then the declared read-only additions.
        let added = additions::declared()
            .iter()
            .filter(|addition| addition.mode == additions::Mode::ReadOnly)
            .count();
        assert_eq!(tools.len(), 29 + added);
        assert_eq!(
            tools[..3]
                .iter()
                .map(|tool| tool["name"].as_str().unwrap())
                .collect::<Vec<_>>(),
            ["desk_status", "desk_ls", "desk_search"]
        );
        assert!(
            tools
                .iter()
                .all(|tool| tool["annotations"]["readOnlyHint"] == true)
        );
    }

    #[test]
    fn tool_errors_use_mcp_content_shape_and_unknown_codes() {
        let output = run(
            br#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"desk_search","arguments":{}}}
{"jsonrpc":"2.0","id":2,"method":"nope"}
{"jsonrpc":"2.0","method":"nope"}
"#,
        );
        let responses: Vec<Value> = output
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect();
        assert_eq!(responses.len(), 2);
        let tool_error = responses
            .iter()
            .find(|response| response["id"] == 1)
            .unwrap();
        let method_error = responses
            .iter()
            .find(|response| response["id"] == 2)
            .unwrap();
        assert_eq!(tool_error["result"]["isError"], true);
        assert_eq!(
            tool_error["result"]["content"][0]["text"],
            "query is required"
        );
        assert_eq!(method_error["error"]["code"], METHOD_NOT_FOUND);
    }

    #[test]
    fn framed_requests_return_framed_responses() {
        let body = br#"{"jsonrpc":"2.0","id":7,"method":"initialize"}"#;
        let input = format!(
            "Content-Length: {}\r\n\r\n{}",
            body.len(),
            String::from_utf8_lossy(body)
        );
        let output = run(input.as_bytes());
        assert!(output.starts_with("Content-Length: "));
        let payload = output.split_once("\r\n\r\n").unwrap().1;
        let response: Value = serde_json::from_str(payload).unwrap();
        assert_eq!(response["id"], 7);
    }

    #[test]
    fn malformed_line_is_parse_error_and_notification_is_silent() {
        let output = run(b"not-json\n{\"jsonrpc\":\"2.0\",\"method\":\"nope\"}\n");
        let responses: Vec<Value> = output
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect();
        assert_eq!(responses.len(), 1);
        assert_eq!(responses[0]["error"]["code"], PARSE_ERROR);
    }

    #[test]
    fn oversized_line_and_truncated_frame_are_rejected_without_output() {
        let oversized = vec![b'x'; MAX_MESSAGE_BYTES + 1];
        let (_output, result) = serve_io(Cursor::new(oversized), Vec::new(), None::<String>, false);
        assert!(result.is_err());

        let (_output, result) = serve_io(
            Cursor::new(b"Content-Length: 10\r\n\r\n{}".to_vec()),
            Vec::new(),
            None::<String>,
            false,
        );
        assert!(result.is_err());
    }

    #[test]
    fn oversized_response_is_rejected_before_writing() {
        let response = RpcResponse {
            jsonrpc: "2.0",
            id: id_from_text("1"),
            result: Some(Value::String("x".repeat(MAX_MESSAGE_BYTES))),
            error: None,
        };
        let output = Arc::new(Mutex::new(Vec::new()));
        let result = write_response(&output, ResponseMode::Line, response);
        assert!(result.is_err());
        assert!(output.lock().unwrap().is_empty());
    }

    /// A declared inline name with no handler is an unknown tool (-32601), not a
    /// tool error. Unreachable through stdio (the table admits only served names),
    /// so the dispatch function is pinned here.
    #[test]
    fn an_inline_name_without_a_handler_is_unknown() {
        let config = ServerConfig {
            version: "test".to_owned(),
            vault: None,
            allow_write: true,
            pdf_context: symdesk_render::pdfops::Context::default(),
            write_error: Mutex::new(None),
            sidecar_anchor: Mutex::new(None),
            room: symroom_cli::McpRoom::new(std::path::PathBuf::from(".")),
            cancelled: Arc::new(AtomicBool::new(false)),
        };
        assert!(call_inline_addition("no_such_inline_tool", None, &config).is_none());
        assert!(call_inline_addition(paperless_tool::NAME, Some("[]"), &config).is_some());
    }

    #[test]
    fn handler_write_error_is_returned_without_a_second_response() {
        let output = Arc::new(Mutex::new(Vec::new()));
        let config = Arc::new(ServerConfig {
            version: "test".to_owned(),
            vault: None,
            allow_write: false,
            pdf_context: symdesk_render::pdfops::Context::default(),
            write_error: Mutex::new(None),
            sidecar_anchor: Mutex::new(None),
            room: symroom_cli::McpRoom::new(std::path::PathBuf::from(".")),
            cancelled: Arc::new(AtomicBool::new(false)),
        });
        let mut calls = vec![(
            ResponseMode::Framed,
            Some(id_from_text("7")),
            thread::spawn(|| -> io::Result<()> { Err(io::Error::other("response exceeds limit")) }),
        )];

        let error = join_calls(&mut calls, &output, &config).unwrap_err();
        assert_eq!(error.to_string(), "response exceeds limit");
        assert!(output.lock().unwrap().is_empty());
    }
}
