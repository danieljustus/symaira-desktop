#![deny(unsafe_code)]

//! The journal's MCP tools embedded in another MCP server
//! (docs/rust-port/mcp-additions.md). `symdesk mcp` lists them next to its own
//! tools and routes their calls here in-process. Definitions and handlers stay
//! the ones of `symdesk room mcp` (`crate::mcp`): this module only adds the
//! signing context an embedding server needs.

use std::{
    panic::{self, AssertUnwindSafe},
    path::PathBuf,
    sync::atomic::AtomicBool,
    time::Instant,
};

use serde_json::Value;

use crate::mcp::{Failure, is_mutating, is_room_tool, run_tool, tools};

/// One tool of the journal's MCP server.
#[derive(Debug, Clone, PartialEq)]
pub struct ToolDefinition {
    pub name: String,
    pub description: String,
    /// The input schema exactly as `symdesk room mcp` lists it (key order is
    /// the embedding server's concern).
    pub input_schema: Value,
    /// `true` when the tool appends a signed event; `false` when it only reads.
    pub mutates: bool,
}

/// Every journal tool, in the order `symdesk room mcp` lists them.
pub fn tool_definitions() -> Vec<ToolDefinition> {
    tools()
        .as_array()
        .into_iter()
        .flatten()
        .map(|item| {
            let name = item["name"].as_str().unwrap_or_default().to_owned();
            ToolDefinition {
                mutates: is_mutating(&name),
                description: item["description"].as_str().unwrap_or_default().to_owned(),
                input_schema: item["inputSchema"].clone(),
                name,
            }
        })
        .collect()
}

/// Where an embedded journal tool call operates.
#[derive(Debug, Clone)]
pub struct EmbeddedRoom {
    room_dir: PathBuf,
    artifact_root: PathBuf,
}

impl EmbeddedRoom {
    /// `$SYMROOM_ROOM_DIR`, else the current directory (the same default the
    /// `symroom` subcommands use); the artifact root is the room directory.
    pub fn from_environment() -> Self {
        let room_dir = std::env::var_os("SYMROOM_ROOM_DIR")
            .filter(|value| !value.is_empty())
            .map_or_else(|| PathBuf::from("."), PathBuf::from);
        Self::new(room_dir)
    }

    pub fn new(room_dir: PathBuf) -> Self {
        Self {
            artifact_root: room_dir.clone(),
            room_dir,
        }
    }
}

/// The result of one embedded journal tool call.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum EmbeddedOutcome {
    /// The tool's text result.
    Text(String),
    /// The tool failed: the text of an `isError` result.
    ToolError(String),
    /// The handler panicked in the Go original: JSON-RPC `-32603`.
    Internal,
}

/// Runs the journal tool `name`; `None` when it is not a journal tool. The
/// signing identity is loaded only for tools that append an event, after the
/// RUST-018 identity-store backup gate, so a missing identity fails that call
/// and never the embedding server.
pub fn call_tool(
    room: &EmbeddedRoom,
    name: &str,
    raw_arguments: Option<&str>,
    cancelled: &AtomicBool,
    received: Instant,
) -> Option<EmbeddedOutcome> {
    if !is_room_tool(name) {
        return None;
    }
    let identity = if is_mutating(name) {
        match embedded_identity() {
            Ok(identity) => Some(identity),
            Err(message) => return Some(EmbeddedOutcome::ToolError(message)),
        }
    } else {
        None
    };
    let outcome = panic::catch_unwind(AssertUnwindSafe(|| {
        run_tool(
            name,
            raw_arguments,
            &room.room_dir,
            &room.artifact_root,
            identity.as_ref(),
            None,
            cancelled,
            received,
        )
    }));
    Some(match outcome {
        Ok(Ok(text)) => EmbeddedOutcome::Text(text),
        Ok(Err(Failure::Tool(message))) => EmbeddedOutcome::ToolError(message),
        Ok(Err(Failure::Panic)) | Err(_) => EmbeddedOutcome::Internal,
    })
}

fn embedded_identity() -> Result<symroom_core::identity::Identity, String> {
    static GATE: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    if !*GATE.get_or_init(|| crate::backup_cli::gate().is_ok()) {
        return Err("the pre-Rust identity backup failed; see stderr".to_owned());
    }
    crate::member_cli::load_identity("")
}
