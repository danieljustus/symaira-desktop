//! MCP child-process broker with lifecycle management.

#![deny(unsafe_code)]

mod client;
mod locate;
mod server;

pub use client::{
    BrokerError, CallToolResult, Client, ContentBlock, InitializeResult, Options,
    SUPPORTED_PROTOCOL_VERSIONS, ServerInfo, Tool, discover, discover_outside_managed,
};
pub use server::{Config, ManagedServer, State};
