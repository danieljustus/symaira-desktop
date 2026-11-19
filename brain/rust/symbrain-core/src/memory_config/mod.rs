//! Memory configuration snapshot shared by the `symbrain memory` CLI and
//! embedders: global TOML, project TOML, then typed environment.
//!
//! The shipped CLI discards the entire merged config on any loader error. In
//! particular, invalid unrelated known fields also discard a database override.
//! The loader therefore returns the ordered list of applied settings as one
//! unit, or `None` when any known field is invalid; consumers apply the
//! entries in order (a later entry overrides an earlier one).
//!
//! Known typed fields of the immutable Go memory config (dcddcef0/CoreKit
//! v0.17.0); unknown keys are ignored.

mod float;
mod schema;
mod value;

use std::ffi::{OsStr, OsString};
use std::path::PathBuf;

use schema::{FIELDS, Kind};

pub use value::parse_bool;

/// One applied setting.
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum Setting {
    /// A scalar rendered as text (TOML strings, booleans and numbers; the
    /// lossy Go string view of an environment value).
    Scalar(String),
    /// A TOML array of strings (`security.trusted_proxies`).
    List(Vec<String>),
}

/// A setting and where in the schema it belongs.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Entry {
    /// Dotted schema path, e.g. `database.path`.
    pub path: &'static str,
    /// The applied value.
    pub setting: Setting,
    /// The raw environment value (possibly not UTF-8); `None` for TOML.
    pub raw: Option<OsString>,
}

impl Entry {
    /// The value as an OS string: the raw environment bytes when the entry
    /// came from the environment, else the scalar text.
    #[must_use]
    pub fn os_value(&self) -> OsString {
        match (&self.raw, &self.setting) {
            (Some(raw), _) => raw.clone(),
            (None, Setting::Scalar(text)) => OsString::from(text),
            (None, Setting::List(_)) => OsString::new(),
        }
    }
}

/// Lossy Go string view of bytes: every invalid byte becomes U+FFFD.
#[must_use]
pub fn go_string(mut value: &[u8]) -> String {
    let mut text = String::new();
    while !value.is_empty() {
        match std::str::from_utf8(value) {
            Ok(valid) => {
                text.push_str(valid);
                break;
            }
            Err(error) => {
                let valid = error.valid_up_to();
                text.push_str(&String::from_utf8_lossy(&value[..valid]));
                text.push('\u{fffd}');
                value = &value[valid + 1..];
            }
        }
    }
    text
}

/// The process-wide snapshot, loaded on first use.
///
/// Go configkit caches the first Load result, including errors. Routing,
/// database resolution and embedding generation must share one snapshot, so
/// every consumer reads this one. `None` means the loader failed and the
/// config is the defaults.
#[must_use]
pub fn snapshot() -> Option<&'static [Entry]> {
    static SNAPSHOT: std::sync::OnceLock<Option<Vec<Entry>>> = std::sync::OnceLock::new();
    SNAPSHOT.get_or_init(load).as_deref()
}

/// The configured `database.path` of the snapshot: the last applied value, or
/// empty when unset (or when the loader failed).
#[must_use]
pub fn snapshot_database() -> OsString {
    database_of(snapshot().unwrap_or(&[]))
}

pub(crate) fn database_of(entries: &[Entry]) -> OsString {
    entries
        .iter()
        .rfind(|entry| entry.path == "database.path")
        .map(Entry::os_value)
        .unwrap_or_default()
}

/// Loads the settings from the real environment, uncached.
///
/// Returns `None` when `HOME` is unset/empty or any known field is invalid.
#[must_use]
pub fn load() -> Option<Vec<Entry>> {
    let cwd = std::env::current_dir().ok();
    load_in(cwd.as_deref(), |name| std::env::var_os(name))
}

/// [`load`] against an explicit working directory and environment lookup.
pub(crate) fn load_in(
    cwd: Option<&std::path::Path>,
    env: impl Fn(&str) -> Option<OsString>,
) -> Option<Vec<Entry>> {
    // configkit checks UserHomeDir before consulting XDG or project/env values.
    let home = env("HOME")
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)?;
    let root = env("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .filter(|path| path.is_absolute())
        .unwrap_or_else(|| home.join(".config"));
    let mut entries = Vec::new();
    merge(&mut entries, &root.join("symmemory/config.toml"))?;
    if let Some(cwd) = cwd {
        merge(&mut entries, &cwd.join(".symmemory.toml"))?;
    }
    for &(path, kind) in FIELDS {
        // configkit explicitly skips maps for environment overrides.
        if matches!(kind, Kind::Map) {
            continue;
        }
        let name = format!("SYMMEMORY_{}", path.replace('.', "_").to_uppercase());
        if let Some(raw) = env(&name).filter(|value| !value.is_empty()) {
            let text = go_string(&os_bytes(&raw));
            value::validate_env(kind, &text)?;
            entries.push(Entry {
                path,
                setting: Setting::Scalar(text),
                raw: Some(raw),
            });
        }
    }
    Some(entries)
}

fn os_bytes(value: &OsStr) -> Vec<u8> {
    use std::os::unix::ffi::OsStrExt;
    value.as_bytes().to_vec()
}

fn merge(entries: &mut Vec<Entry>, path: &std::path::Path) -> Option<()> {
    let content = match std::fs::read_to_string(path) {
        Ok(content) => content,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Some(()),
        Err(_) => return None,
    };
    let document = content.parse::<toml_edit::DocumentMut>().ok()?;
    for &(path, kind) in FIELDS {
        let mut item = document.as_item();
        for segment in path.split('.') {
            let Some(table) = item.as_table_like() else {
                // A non-table section is silently ignored by configkit.
                item = &toml_edit::Item::None;
                break;
            };
            let Some(next) = table.get(segment) else {
                item = &toml_edit::Item::None;
                break;
            };
            item = next;
        }
        // configkit v0.18.2 applies present values, including false, zero and
        // empty strings.
        if item.is_none() {
            continue;
        }
        value::validate_item(kind, item)?;
        let setting = if let Some(value) = item.as_str() {
            Setting::Scalar(value.to_owned())
        } else if let Some(value) = item.as_bool() {
            Setting::Scalar(if value { "true" } else { "false" }.to_owned())
        } else if let Some(value) = item.as_float() {
            Setting::Scalar(value.to_string())
        } else if let Some(value) = item.as_integer() {
            Setting::Scalar(value.to_string())
        } else if let Some(array) = item.as_array()
            && path == "security.trusted_proxies"
        {
            Setting::List(
                array
                    .iter()
                    .filter_map(|entry| entry.as_str().map(str::to_owned))
                    .collect(),
            )
        } else {
            continue;
        };
        entries.push(Entry {
            path,
            setting,
            raw: None,
        });
    }
    Some(())
}

#[cfg(test)]
mod tests;
