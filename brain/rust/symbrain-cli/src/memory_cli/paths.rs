//! Native memory paths contracts.

use super::{PathBuf, Store, Write, exit};

/// Resolves the memory database the native commands open.
///
/// Delegates to `symbrain_core::paths::resolve_memory_db_path`, which owns the
/// precedence (`--db`, configured database, `SYMBRAIN_MEMORY_DB_PATH`, data
/// directory) so that embedders resolve the same file.
pub(crate) fn resolve_db_path(override_path: Option<&std::ffi::OsStr>) -> PathBuf {
    symbrain_core::paths::resolve_memory_db_path(override_path)
}

/// Opens (creating when absent) the store the way the shipped commands do;
/// every failure keeps the shipped `<verb>: open memory database:` diagnostic.
pub(super) fn open_store(
    stderr: &mut dyn Write,
    verb: &str,
    override_path: Option<&std::ffi::OsStr>,
) -> Result<Store, u8> {
    let db_path = resolve_db_path(override_path);
    Store::open(&db_path).map_err(|err| {
        let _ = writeln!(
            stderr,
            "symbrain memory {verb}: open memory database: {err}"
        );
        exit::GENERIC
    })
}
