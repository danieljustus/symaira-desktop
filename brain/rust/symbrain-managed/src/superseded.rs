//! Cores that `symbrain setup` used to download and now ship with the product.
//!
//! `symdesk` and `symbrowse` are built and released from the same tag as
//! `symbrain` (Homebrew formulas `symdesk` and `symbrain`), so the managed
//! manifest no longer lists them. Copies that an older `symbrain setup`
//! left in `~/.symaira/bin` are reported by `symbrain doctor`, never deleted.
//! The reviewed table is `assets/superseded-cores.json`; the frozen-transcript
//! replay (`scripts/rust-differential.py`) reads the same file to drop these
//! cores from the sealed Go output.

use serde::Deserialize;

use crate::ManagedError;

/// One core that is no longer a managed download.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct SupersededCore {
    /// Executable name, also the name of the archived managed copy.
    pub binary: String,
    /// Release archive that carries it: `symbrain` or `symdesk`.
    pub ships_with: String,
    /// Homebrew formula that installs it.
    pub homebrew_formula: String,
}

#[derive(Deserialize)]
struct Table {
    schema_version: u32,
    cores: Vec<SupersededCore>,
}

/// The superseded cores, in declaration order.
///
/// # Errors
/// Returns a schema error when the embedded table no longer decodes.
pub fn superseded_cores() -> Result<Vec<SupersededCore>, ManagedError> {
    let table: Table = serde_json::from_slice(include_bytes!("../assets/superseded-cores.json"))
        .map_err(|error| ManagedError::Manifest(error.to_string()))?;
    if table.schema_version != 1 {
        return Err(ManagedError::Manifest(format!(
            "superseded cores: unsupported schema_version {}",
            table.schema_version
        )));
    }
    Ok(table.cores)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Manifest;

    #[test]
    fn table_names_symdesk_and_symbrowse_and_no_manifest_core() {
        let table = superseded_cores().unwrap();
        let names: Vec<_> = table.iter().map(|core| core.binary.as_str()).collect();
        assert_eq!(names, ["symdesk", "symbrowse"]);
        let manifest = Manifest::load_embedded().unwrap();
        for core in &table {
            assert!(
                !manifest
                    .cores
                    .values()
                    .any(|managed| managed.binary_name == core.binary),
                "{} must not be a managed download any more",
                core.binary
            );
            assert!(matches!(core.ships_with.as_str(), "symbrain" | "symdesk"));
        }
    }
}
