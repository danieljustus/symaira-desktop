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
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError};
use std::thread::JoinHandle;
use std::time::Duration;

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
    let present: Vec<&Pair> = pairs
        .iter()
        .filter(|pair| pair.from.is_dir() && !pair.to.exists())
        .collect();
    if present.is_empty() {
        crate::create_private_dir(store)?;
        crate::write_atomic(
            &marker,
            &serde_json::json!({
                "schema": 1, "app": app, "created_at": crate::clock::utc_now(),
                "state": "none",
            }),
        )?;
        return Ok(Outcome::NoState);
    }
    crate::create_private_dir(store)?;
    let Some(_slot) = lock::try_acquire(store, app)? else {
        return Ok(Outcome::InProgress);
    };
    if fs::symlink_metadata(&marker).is_ok() {
        return Ok(Outcome::AlreadyDone);
    }
    lock::remove_orphans(store, app);
    let partial = store.join(format!(".{app}-resume.partial"));
    let result = copy_into(app, &present, &partial, cancel).and_then(|(files, bytes)| {
        verify::verify_tree(&partial)?;
        let manifest = verify::read_manifest(&partial)?;
        for pair in &present {
            commit(&manifest, pair, &partial)?;
        }
        crate::write_atomic(
            &marker,
            &serde_json::json!({
                "schema": 1, "app": app, "created_at": crate::clock::utc_now(),
                "state": "copied", "partial": partial.to_string_lossy(),
                "files": files, "bytes": bytes,
            }),
        )?;
        Ok((files, bytes))
    });
    match result {
        Ok((files, bytes)) => Ok(Outcome::Created {
            dir: partial,
            files,
            bytes,
        }),
        Err(error) => {
            // A cancelled copy is kept so the next run resumes it.
            if error.kind() != io::ErrorKind::Interrupted {
                let _ = fs::remove_dir_all(&partial);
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

/// Publishes one verified root with an atomic rename; an existing target
/// (which may have appeared while we copied) always wins.
fn commit(manifest: &serde_json::Value, pair: &Pair, partial: &Path) -> io::Result<()> {
    if pair.to.exists() {
        return Ok(());
    }
    let Some(parent) = pair.to.parent() else {
        return Err(invalid(format!("no parent for {}", pair.to.display())));
    };
    crate::create_private_dir(parent)?;
    let temp = sibling_temp(parent, &pair.to, pair.label);
    copy::copy_root(
        &partial.join(pair.label),
        &temp,
        pair.label,
        &mut copy::Walk::new(&AtomicBool::new(false)),
    )?;
    verify::verify_label(manifest, pair.label, &temp)?;
    match fs::rename(&temp, &pair.to) {
        Ok(()) => Ok(()),
        Err(error) if pair.to.exists() => {
            // Someone created the new root concurrently: new wins.
            let _ = fs::remove_dir_all(&temp);
            Err(error)
        }
        Err(error) => Err(error),
    }
}

fn sibling_temp(parent: &Path, target: &Path, label: &str) -> PathBuf {
    let name = target
        .file_name()
        .map(OsStr::to_string_lossy)
        .unwrap_or_default();
    parent.join(format!(
        ".{name}.symaira-migrate-{label}-{}",
        std::process::id()
    ))
}

fn hex(value: &OsStr) -> String {
    crate::hex(value)
}

/// A bounded background migration handle for process entrypoints. The worker
/// only writes state; diagnostics go to stderr, never to MCP stdout.
#[must_use]
pub fn start(app: &str, pairs: Vec<Pair>, store: PathBuf) -> Migration {
    if crate::disabled() {
        return Migration::idle(app.to_owned(), true);
    }
    let (sender, receiver) = mpsc::channel();
    let watcher = Arc::new(AtomicBool::new(false));
    let name = app.to_owned();
    let cancel = Arc::clone(&watcher);
    let spawned = std::thread::Builder::new()
        .name("symaira-layout-copy".into())
        .spawn(move || {
            let result = ensure_cancellable(&name, &pairs, &store, &cancel);
            let _ = sender.send(report(&name, result));
        });
    match spawned {
        Ok(worker) => Migration {
            app: app.to_owned(),
            done: Some(receiver),
            cancel: watcher,
            worker: Some(worker),
        },
        Err(error) => {
            notice(&format!(
                "{app}: state layout copy could not start: {error}"
            ));
            Migration::idle(app.to_owned(), false)
        }
    }
}

/// Handle of a background layout copy; mirrors [`crate::Backup`].
pub struct Migration {
    app: String,
    done: Option<Receiver<bool>>,
    cancel: Arc<AtomicBool>,
    worker: Option<JoinHandle<()>>,
}

impl Migration {
    fn idle(app: String, ok: bool) -> Self {
        let (sender, receiver) = mpsc::channel();
        let _ = sender.send(ok);
        Self {
            app,
            done: Some(receiver),
            cancel: Arc::new(AtomicBool::new(false)),
            worker: None,
        }
    }

    /// Waits up to `budget`; a still-running copy continues in the background.
    pub fn settle(&mut self, budget: Duration) -> bool {
        if let Some(ok) = self.wait(budget) {
            return ok;
        }
        notice(&format!(
            "{}: copying legacy state in the background; continuing without waiting (the copy is verified before it counts)",
            self.app
        ));
        true
    }

    /// Lets a running copy continue for at most `budget`, then cancels it.
    pub fn finish(mut self, budget: Duration) {
        let _ = self.wait(budget);
    }

    fn wait(&mut self, budget: Duration) -> Option<bool> {
        let done = self.done.as_ref()?;
        match done.recv_timeout(budget) {
            Ok(ok) => {
                self.done = None;
                Some(ok)
            }
            Err(RecvTimeoutError::Disconnected) => {
                self.done = None;
                notice(&format!(
                    "{}: state layout copy failed: the worker stopped unexpectedly",
                    self.app
                ));
                Some(false)
            }
            Err(RecvTimeoutError::Timeout) => None,
        }
    }
}

impl Drop for Migration {
    fn drop(&mut self) {
        let Some(worker) = self.worker.take() else {
            return;
        };
        self.cancel.store(true, Ordering::Relaxed);
        if let Some(done) = self.done.take() {
            let _ = done.recv_timeout(Duration::from_secs(2));
        }
        if worker.is_finished() {
            let _ = worker.join();
        }
    }
}

fn report(app: &str, result: io::Result<Outcome>) -> bool {
    match result {
        Ok(Outcome::Created { dir, files, .. }) => {
            notice(&format!(
                "{app}: copied {files} state files into the symaira layout ({}); old directories were left untouched",
                dir.display()
            ));
            true
        }
        Ok(Outcome::InProgress) => {
            notice(&format!(
                "{app}: another process is already copying legacy state"
            ));
            true
        }
        Ok(_) => true,
        Err(error) if error.kind() == io::ErrorKind::Interrupted => {
            notice(&format!(
                "{app}: state copy paused; it resumes on the next run"
            ));
            true
        }
        Err(error) => {
            notice(&format!(
                "{app}: one-time state copy failed: {error}\n{app}: no marker was written; the copy is retried on the next run"
            ));
            false
        }
    }
}

fn notice(message: &str) {
    let _ = writeln!(io::stderr(), "{message}");
}
