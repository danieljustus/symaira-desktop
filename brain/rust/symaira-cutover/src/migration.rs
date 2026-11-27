//! One-time copy of legacy Symaira Desktop/Brain state into the unified
//! `symaira` XDG layout.
//!
//! Unlike [`crate::ensure`] (which backs state up into the cutover store),
//! this module copies old roots into their new locations. The source is never
//! moved or modified. A verified manifest for the partial tree, a per-layout
//! marker, an advisory lock and a resumable copy give the same safety
//! properties as the Go-era backup. When a new root already exists, that root
//! wins and is left untouched; the old directory is reported by `doctor`.

use std::ffi::OsStr;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};

use crate::{MANIFEST, Outcome, copy, invalid, lock, verify};

/// One old-to-new state-root pair. `label` is the stable manifest key.
#[derive(Debug, Clone)]
pub struct Pair {
    /// Stable directory name inside the partial tree (`config`, `agents-data`, ...).
    pub label: &'static str,
    /// Legacy directory, copied from and never modified.
    pub from: PathBuf,
    /// New directory, written only when it does not exist yet.
    pub to: PathBuf,
}

/// Copies the eligible roots once, synchronously.
///
/// # Errors
/// Returns an error when a root cannot be copied or verified; the marker is
/// then not written and a later run retries. An interrupted copy keeps its
/// partial tree for resumption.
pub fn ensure(app: &str, pairs: &[Pair], store: &Path) -> io::Result<Outcome> {
    ensure_cancellable(app, pairs, store, &AtomicBool::new(false))
}

fn ensure_cancellable(
    app: &str,
    pairs: &[Pair],
    store: &Path,
    cancel: &AtomicBool,
) -> io::Result<Outcome> {
    let marker = store.join(format!("{app}.json"));
    if fs::symlink_metadata(&marker).is_ok() {
        return Ok(Outcome::AlreadyDone);
    }
    // New state wins: a root that already exists is never overwritten or
    // merged, and an old root left beside it is reported by `doctor`.
    // Snapshot the roots *before* any copy: a target that appears later was
    // created by a running command and must never be recorded as "pre-existing".
    let present: Vec<&Pair> = pairs
        .iter()
        .filter(|pair| pair.from.is_dir() && !pair.to.exists())
        .collect();
    let skipped: Vec<&Pair> = pairs
        .iter()
        .filter(|pair| pair.from.is_dir() && pair.to.exists())
        .collect();
    let labels = |roots: &[&Pair]| -> Vec<serde_json::Value> {
        roots.iter().map(|pair| pair.label.into()).collect()
    };
    if present.is_empty() {
        crate::create_private_dir(store)?;
        crate::write_atomic(
            &marker,
            &serde_json::json!({
                "schema": 1, "app": app, "created_at": crate::clock::utc_now(),
                "state": "none", "roots_skipped_preexisting": labels(&skipped),
            }),
        )?;
        return Ok(Outcome::NoState);
    }
    crate::create_private_dir(store)?;
    // Wait for a live copier: proceeding on an empty new layout would let the
    // first command create roots that then defeat the copy ("new wins").
    let _slot = lock::acquire(store, app)?;
    if fs::symlink_metadata(&marker).is_ok() {
        return Ok(Outcome::AlreadyDone);
    }
    lock::remove_orphans(store, app);
    let partial = store.join(format!(".{app}-resume.partial"));
    let result = copy_into(app, &present, &partial, cancel).and_then(|(files, bytes)| {
        verify::verify_tree(&partial)?;
        let manifest = verify::read_manifest(&partial)?;
        for pair in &present {
            commit(&manifest, pair, &partial, cancel)?;
        }
        crate::write_atomic(
            &marker,
            &serde_json::json!({
                "schema": 1, "app": app, "created_at": crate::clock::utc_now(),
                "state": "copied", "roots_copied": labels(&present),
                "roots_skipped_preexisting": labels(&skipped),
                "files": files, "bytes": bytes,
            }),
        )?;
        Ok((files, bytes))
    });
    match result {
        Ok((files, bytes)) => {
            // The old roots stay untouched; no second full copy is retained.
            let _ = fs::remove_dir_all(&partial);
            Ok(Outcome::Created {
                dir: partial,
                files,
                bytes,
            })
        }
        Err(error) => {
            // A cancelled copy is kept so the next run resumes it.
            if error.kind() != io::ErrorKind::Interrupted {
                let _ = fs::remove_dir_all(&partial);
                for pair in &present {
                    let temp = sibling_temp(pair);
                    let _ = fs::remove_dir_all(&temp);
                }
            }
            Err(error)
        }
    }
}

fn copy_into(
    app: &str,
    pairs: &[&Pair],
    partial: &Path,
    cancel: &AtomicBool,
) -> io::Result<(u64, u64)> {
    crate::create_private_dir(partial)?;
    for child in fs::read_dir(partial)? {
        let child = child?;
        if !pairs.iter().any(|pair| child.file_name() == pair.label) {
            let path = child.path();
            if child.file_type()?.is_dir() {
                fs::remove_dir_all(path)?;
            } else {
                fs::remove_file(path)?;
            }
        }
    }
    let mut walk = copy::Walk::new(cancel);
    for pair in pairs {
        copy::copy_root(&pair.from, &partial.join(pair.label), pair.label, &mut walk)?;
    }
    let roots: Vec<_> = pairs
        .iter()
        .map(|pair| {
            serde_json::json!({
                "label": pair.label,
                "from": pair.from.to_string_lossy(),
                "to": pair.to.to_string_lossy(),
                "from_hex": hex(pair.from.as_os_str()),
                "to_hex": hex(pair.to.as_os_str()),
            })
        })
        .collect();
    let manifest = serde_json::json!({
        "schema": 1,
        "app": app,
        "created_at": crate::clock::utc_now(),
        "migration": "copy, never move; a new root wins over an old one",
        "roots": roots,
        "entries": walk.entries,
    });
    crate::write_atomic(&partial.join(MANIFEST), &manifest)?;
    copy::sync_dirs(partial)?;
    Ok(walk.totals)
}

/// Publishes one verified root. The verified partial subtree is renamed into
/// place (one pass, same filesystem); only a cross-device target falls back to
/// a sibling temp copy, which is always removed on failure.
fn commit(
    manifest: &serde_json::Value,
    pair: &Pair,
    partial: &Path,
    cancel: &AtomicBool,
) -> io::Result<()> {
    if cancel.load(Ordering::Relaxed) {
        return Err(io::Error::new(
            io::ErrorKind::Interrupted,
            "state copy cancelled",
        ));
    }
    if pair.to.exists() {
        // This root appeared after the migration started: it is new state
        // created by a running command, not a pre-existing root. Silently
        // skipping it would write a false `copied` marker.
        return Err(invalid(format!(
            "{} appeared during the state copy; refusing to claim it as migrated",
            pair.to.display()
        )));
    }
    let source = partial.join(pair.label);
    let Some(parent) = pair.to.parent() else {
        return Err(invalid(format!("no parent for {}", pair.to.display())));
    };
    crate::create_private_dir(parent)?;
    match fs::rename(&source, &pair.to) {
        Ok(()) => return Ok(()),
        Err(error) if error.kind() != io::ErrorKind::CrossesDevices => return Err(error),
        Err(_) => {}
    }
    let temp = sibling_temp(pair);
    let result = (|| {
        copy::copy_root(
            &source,
            &temp,
            pair.label,
            &mut copy::Walk::new(cancel),
        )?;
        verify::verify_label(manifest, pair.label, &temp)?;
        if pair.to.exists() {
            return Err(invalid(format!(
                "{} appeared during the state copy",
                pair.to.display()
            )));
        }
        fs::rename(&temp, &pair.to)
    })();
    if result.is_err() {
        let _ = fs::remove_dir_all(&temp);
    }
    result
}

fn sibling_temp(pair: &Pair) -> PathBuf {
    let parent = pair.to.parent().unwrap_or_else(|| Path::new("."));
    let name = pair
        .to
        .file_name()
        .map(OsStr::to_string_lossy)
        .unwrap_or_default();
    parent.join(format!(
        ".{name}.symaira-migrate-{}-{}",
        pair.label,
        std::process::id()
    ))
}

fn hex(value: &OsStr) -> String {
    crate::hex(value)
}

