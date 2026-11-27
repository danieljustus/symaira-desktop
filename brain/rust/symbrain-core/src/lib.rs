#![deny(unsafe_code)]

pub mod config;
pub mod env_alias;
pub mod exit;
pub mod go_json_float;
mod go_text;
pub mod hex;
pub mod json_order;
mod json_string;
pub mod memory_config;
pub mod namespace;
pub mod output;
pub mod paths;
pub mod version;
pub mod xdg;

#[cfg(test)]
mod paths_memory_db_tests;

pub use output::{OutputError, OutputFormat};
pub use paths::Location;
pub use version::VersionInfo;

pub use go_text::GoText;
pub use json_string::go_json_string_bytes;
