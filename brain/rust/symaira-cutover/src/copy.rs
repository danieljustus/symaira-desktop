//! Non-following recursive copy that records a manifest entry per node.
use std::collections::HashSet;
use std::ffi::{OsStr, OsString};
use std::fs;
use std::io::{self, Read, Write};
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt, symlink};
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::SystemTime;

use sha2::{Digest, Sha256};

use crate::{hex, hex_bytes};

/// Attempts per file before a concurrently changing source fails the backup.
const STABLE_ATTEMPTS: usize = 3;

/// Manifest entries and `(files, bytes)` totals collected while copying, plus
/// the flag that aborts the copy.
pub(crate) struct Walk<'a> {
    pub(crate) entries: Vec<serde_json::Value>,
    pub(crate) totals: (u64, u64),
    cancel: &'a AtomicBool,
}

impl<'a> Walk<'a> {
    pub(crate) fn new(cancel: &'a AtomicBool) -> Self {
        Self {
            entries: Vec::new(),
            totals: (0, 0),
            cancel,
        }
    }

    fn check(&self) -> io::Result<()> {
        if self.cancel.load(Ordering::Relaxed) {
            return Err(io::Error::new(
                io::ErrorKind::Interrupted,
                "state backup cancelled",
            ));
        }
        Ok(())
    }
}

pub(crate) fn copy_root(
    src: &Path,
    dest: &Path,
    label: &str,
    walk: &mut Walk<'_>,
) -> io::Result<()> {
    // The root itself may be a symlink (dotfile managers); its target is
    // copied. Links below the root are preserved as links, never followed.
    copy_dir(src, dest, Path::new(""), label, walk)
}

/// Flushes every directory below `root` (and `root`): the one durability
/// point of a backup, instead of an `F_FULLFSYNC` per copied file.
pub(crate) fn sync_dirs(root: &Path) -> io::Result<()> {
    for child in fs::read_dir(root)? {
        let child = child?;
        if child.file_type()?.is_dir() {
            sync_dirs(&child.path())?;
        }
    }
    fs::File::open(root)?.sync_all()
}

fn copy_dir(
    src: &Path,
    dest: &Path,
    rel: &Path,
    label: &str,
    walk: &mut Walk<'_>,
) -> io::Result<()> {
    walk.check()?;
    let mode = fs::metadata(src)?.permissions().mode() & 0o7777;
    // A directory left by a cancelled run is resumed, not recopied.
    let resumed = fs::symlink_metadata(dest).is_ok_and(|meta| meta.is_dir());
    if resumed {
        fs::set_permissions(dest, fs::Permissions::from_mode(0o700))?;
    } else {
        clear(dest)?;
        fs::DirBuilder::new().mode(0o700).create(dest)?;
    }
    walk.entries
        .push(entry(label, rel, "dir", mode, None, None));
    let mut children: Vec<_> = fs::read_dir(src)?.collect::<io::Result<_>>()?;
    children.sort_by_key(fs::DirEntry::file_name);
    let (grouped, groups) = wal_groups(&children);
    if resumed {
        // Sources deleted since the cancelled run must not stay in the backup.
        for stale in fs::read_dir(dest)? {
            let stale = stale?;
            if !children.iter().any(|c| c.file_name() == stale.file_name()) {
                clear(&stale.path())?;
            }
        }
    }
    for name in groups {
        copy_wal_group(src, dest, &name, label, rel, walk)?;
    }
    for child in children {
        let name = child.file_name();
        if grouped.contains(&name) {
            continue;
        }
        let (from, to, child_rel) = (src.join(&name), dest.join(&name), rel.join(&name));
        let meta = fs::symlink_metadata(&from)?;
        let kind = meta.file_type();
        if kind.is_dir() {
            copy_dir(&from, &to, &child_rel, label, walk)?;
        } else if kind.is_symlink() {
            let target = fs::read_link(&from)?;
            clear(&to)?;
            symlink(&target, &to)?;
            let mut value = entry(label, &child_rel, "symlink", 0, None, None);
            value["target_hex"] = hex(target.as_os_str()).into();
            walk.entries.push(value);
        } else if kind.is_file() {
            let (sha, size) = copy_file(&from, &to, walk)?;
            #[cfg(test)]
            crate::tests_wal::after_db_copy(&from);
            let file_mode = meta.permissions().mode() & 0o7777;
            fs::set_permissions(&to, fs::Permissions::from_mode(file_mode))?;
            walk.entries.push(entry(
                label,
                &child_rel,
                "file",
                file_mode,
                Some(sha),
                Some(size),
            ));
            walk.totals.0 += 1;
            walk.totals.1 += size;
        }
        // Sockets, FIFOs and devices are runtime endpoints, not state; skipped.
    }
    fs::set_permissions(dest, fs::Permissions::from_mode(mode))
}

fn suffix_base(name: &OsStr, suffix: &str) -> Option<OsString> {
    let bytes = name.as_bytes();
    let tail = suffix.as_bytes();
    bytes
        .strip_suffix(tail)
        .map(|base| OsString::from_vec(base.to_vec()))
}

fn with_suffix(base: &OsStr, suffix: &str) -> OsString {
    let mut bytes = base.as_bytes().to_vec();
    bytes.extend_from_slice(suffix.as_bytes());
    OsString::from_vec(bytes)
}

/// Groups of WAL-mode SQLite files that must be copied as one consistent set.
/// The database file, its `-shm` and its `-wal` siblings are all included.
fn wal_groups(children: &[fs::DirEntry]) -> (HashSet<OsString>, Vec<Vec<OsString>>) {
    let names: HashSet<OsString> = children.iter().map(fs::DirEntry::file_name).collect();
    let mut grouped = HashSet::new();
    let mut groups = Vec::new();
    for name in &names {
        if grouped.contains(name) {
            continue;
        }
        let Some(base) = suffix_base(name, "-wal").or_else(|| suffix_base(name, "-shm")) else {
            continue;
        };
        if !names.contains(&base) {
            continue;
        }
        let mut members = vec![base.clone()];
        for suffix in ["-shm", "-wal"] {
            let sibling = with_suffix(&base, suffix);
            if names.contains(&sibling) {
                members.push(sibling);
            }
        }
        members.sort();
        grouped.extend(members.iter().cloned());
        groups.push(members);
    }
    (grouped, groups)
}

fn group_stamps(src: &Path, members: &[OsString]) -> io::Result<Vec<(u64, Option<SystemTime>)>> {
    members.iter().map(|name| stamp(&src.join(name))).collect()
}

/// Copies a db/-wal/-shm group, retrying the whole group if any member changed
/// during the copy. A checksum proves copy-vs-copy; re-statting the group
/// proves the three files still describe one point in time.
fn copy_wal_group(
    src: &Path,
    dest: &Path,
    members: &[OsString],
    label: &str,
    rel: &Path,
    walk: &mut Walk<'_>,
) -> io::Result<()> {
    const GROUP_ATTEMPTS: usize = 3;
    for _ in 0..GROUP_ATTEMPTS {
        walk.check()?;
        let before = group_stamps(src, members)?;
        let mut entries = Vec::new();
        let mut files = 0_u64;
        let mut bytes = 0_u64;
        for name in members {
            let (from, to, child_rel) = (src.join(name), dest.join(name), rel.join(name));
            let (sha, size) = copy_file(&from, &to, walk)?;
            #[cfg(test)]
            crate::tests_wal::after_db_copy(&from);
            let mode = fs::symlink_metadata(&from)?.permissions().mode() & 0o7777;
            fs::set_permissions(&to, fs::Permissions::from_mode(mode))?;
            entries.push(entry(
                label,
                &child_rel,
                "file",
                mode,
                Some(sha),
                Some(size),
            ));
            files += 1;
            bytes += size;
        }
        if group_stamps(src, members)? == before {
            walk.entries.extend(entries);
            walk.totals.0 += files;
            walk.totals.1 += bytes;
            return Ok(());
        }
        // A checkpoint or writer moved the group; discard this mixed snapshot.
        for name in members {
            clear(&dest.join(name))?;
        }
    }
    Err(io::Error::other(format!(
        "SQLite WAL group in {} kept changing while it was copied; stop the writer and retry",
        src.display()
    )))
}

/// Removes whatever sits at `path` (a leftover of a cancelled run); absent is fine.
fn clear(path: &Path) -> io::Result<()> {
    match fs::symlink_metadata(path) {
        Ok(meta) if meta.is_dir() => fs::remove_dir_all(path),
        Ok(_) => fs::remove_file(path),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error),
    }
}

/// A file copied by a cancelled run carries the source's size and mtime (set
/// only after a complete, stable copy); it is hashed again instead of copied.
fn resume_file(from: &Path, to: &Path) -> io::Result<Option<(String, u64)>> {
    let Ok(meta) = fs::symlink_metadata(to) else {
        return Ok(None);
    };
    let before = stamp(from)?;
    if !meta.is_file() || before.1.is_none() || (meta.len(), meta.modified().ok()) != before {
        return Ok(None);
    }
    let (sha, size) = crate::sha256_file(to)?;
    Ok((stamp(from)? == before && size == before.0).then_some((sha, size)))
}

fn copy_file(from: &Path, to: &Path, walk: &Walk<'_>) -> io::Result<(String, u64)> {
    if let Some(done) = resume_file(from, to)? {
        return Ok(done);
    }
    for _ in 0..STABLE_ATTEMPTS {
        walk.check()?;
        #[cfg(test)]
        crate::tests_background::slow_down(from);
        let before = stamp(from)?;
        clear(to)?;
        let mut source = fs::File::open(from)?;
        let mut target = fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(to)?;
        let mut hasher = Sha256::new();
        let mut buffer = vec![0_u8; 64 * 1024];
        let mut size = 0_u64;
        loop {
            let read = source.read(&mut buffer)?;
            if read == 0 {
                break;
            }
            hasher.update(&buffer[..read]);
            target.write_all(&buffer[..read])?;
            size += read as u64;
            walk.check()?;
        }
        if stamp(from)? == before && before.0 == size {
            if let Some(modified) = before.1 {
                target.set_modified(modified)?;
            }
            return Ok((hex_bytes(&hasher.finalize()), size));
        }
    }
    Err(io::Error::other(format!(
        "{} kept changing while it was copied; stop the process writing it and retry",
        from.display()
    )))
}

fn stamp(path: &Path) -> io::Result<(u64, Option<SystemTime>)> {
    let meta = fs::metadata(path)?;
    Ok((meta.len(), meta.modified().ok()))
}

fn entry(
    label: &str,
    rel: &Path,
    kind: &str,
    mode: u32,
    sha256: Option<String>,
    size: Option<u64>,
) -> serde_json::Value {
    let mut value = serde_json::json!({
        "label": label,
        "path": rel.to_string_lossy(),
        "path_hex": hex(rel.as_os_str()),
        "kind": kind,
    });
    if kind != "symlink" {
        value["mode"] = mode.into();
    }
    if let Some(sha256) = sha256 {
        value["sha256"] = sha256.into();
    }
    if let Some(size) = size {
        value["size"] = size.into();
    }
    value
}
