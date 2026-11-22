//! Database directory creation with the shipped store's exact semantics.
//!
//! The Go store creates the database's directory with a symlink-refusing walk
//! (mode `0700`, process umask applied), not with `MkdirAll`. Directories keep
//! the narrower mode, non-root-owned symlinks and non-directories are refused,
//! and every failure carries the Go `PathError` text.

use std::path::Path;

mod absolute;
use absolute::absolute_directory;

/// Go `filepath.Dir`: everything up to the last separator, cleaned.
pub(crate) fn go_dir(path: &Path) -> Vec<u8> {
    use std::os::unix::ffi::OsStrExt;

    let bytes = path.as_os_str().as_bytes();
    let end = bytes
        .iter()
        .rposition(|&byte| byte == b'/')
        .map_or(0, |index| index + 1);
    go_clean(&bytes[..end])
}

/// Go `filepath.Clean` for slash-separated byte paths.
pub(crate) fn go_clean(path: &[u8]) -> Vec<u8> {
    let rooted = path.first() == Some(&b'/');
    let mut stack: Vec<&[u8]> = Vec::new();
    for element in path.split(|&byte| byte == b'/') {
        match element {
            b"" | b"." => {}
            b".." => {
                if stack.last().is_some_and(|last| *last != b"..") {
                    stack.pop();
                } else if !rooted {
                    stack.push(element);
                }
            }
            _ => stack.push(element),
        }
    }
    let mut cleaned = Vec::new();
    if rooted {
        cleaned.push(b'/');
    }
    cleaned.extend(stack.join(&b'/'));
    if cleaned.is_empty() {
        cleaned.push(b'.');
    }
    cleaned
}

/// Go `errno` text: the lower-cased platform message without Rust's suffix.
fn errno_text(error: &std::io::Error) -> String {
    let text = error.to_string();
    let text = text
        .rsplit_once(" (os error ")
        .map_or(text.as_str(), |(message, _)| message);
    let mut characters = text.chars();
    characters.next().map_or_else(String::new, |first| {
        first.to_lowercase().chain(characters).collect()
    })
}

const ENOTDIR: i32 = 20;
#[cfg(all(unix, target_os = "linux"))]
const ELOOP: i32 = 40;
#[cfg(all(unix, not(target_os = "linux")))]
const ELOOP: i32 = 62;

fn path_error(operation: &str, path: &[u8], error: &std::io::Error) -> String {
    format!(
        "{operation} {}: {}",
        String::from_utf8_lossy(path),
        errno_text(error)
    )
}

/// Creates `directory` (relative paths against the cwd) like `SafeMkdirAll`.
///
/// # Errors
/// Returns the shipped `PathError` text without any outer wrapping.
pub(crate) fn safe_mkdir_all(directory: &[u8]) -> Result<(), String> {
    walk_directory(directory, Walk::Create)
}

/// Checks the directory of the database at `path` exactly as [`crate::Store::open`]
/// meets it, without creating anything.
///
/// It runs the same walk as the open's `SafeMkdirAll`: the directory is
/// `go_dir(path)` (Go-style cleaning first, so `link/..` never visits `link`),
/// a relative path is joined to the logical `PWD` when that names the working
/// directory, every existing component must be a directory, and a symlink is
/// followed only when root owns it. A component that does not exist ends the
/// walk with success: the open would create it and everything below it.
///
/// This is the one implementation of that rule. Callers that only predict the
/// open (a status look that must not write) use it instead of restating the
/// rule; a refusal here is a refusal by [`crate::Store::open`].
///
/// # Errors
/// Returns the shipped `PathError` text the open reports inside its
/// `failed to create database directory` wrapper.
pub fn check_database_directory(path: &Path) -> Result<(), String> {
    walk_directory(&go_dir(path), Walk::CheckOnly)
}

/// Whether the walk creates the missing directories.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Walk {
    Create,
    CheckOnly,
}

fn walk_directory(directory: &[u8], walk: Walk) -> Result<(), String> {
    use std::ffi::OsStr;
    use std::os::unix::ffi::{OsStrExt, OsStringExt};
    use std::os::unix::fs::{DirBuilderExt, MetadataExt};

    let absolute = absolute_directory(directory)?;
    let mut current: Vec<u8> = vec![b'/'];
    let components = absolute
        .split(|&byte| byte == b'/')
        .filter(|part| !part.is_empty());
    for component in components {
        if current.last() != Some(&b'/') {
            current.push(b'/');
        }
        current.extend_from_slice(component);
        let target = Path::new(OsStr::from_bytes(&current)).to_path_buf();
        let metadata = match std::fs::symlink_metadata(&target) {
            Ok(metadata) => metadata,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                if walk == Walk::CheckOnly {
                    return Ok(());
                }
                std::fs::DirBuilder::new()
                    .mode(0o700)
                    .create(&target)
                    .map_err(|error| path_error("mkdir", &current, &error))?;
                continue;
            }
            Err(error) => return Err(path_error("lstat", &current, &error)),
        };
        if metadata.file_type().is_symlink() {
            // Root-owned symlinks (such as macOS /var) are trusted system
            // links; every other symlink is refused.
            if metadata.uid() != 0 {
                let error = std::io::Error::from_raw_os_error(ELOOP);
                return Err(path_error("mkdir", &current, &error));
            }
            let real = std::fs::canonicalize(&target)
                .map_err(|error| path_error("lstat", &current, &error))?;
            current = real.into_os_string().into_vec();
            continue;
        }
        if !metadata.is_dir() {
            let error = std::io::Error::from_raw_os_error(ENOTDIR);
            return Err(path_error("mkdir", &current, &error));
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clean_and_dir_follow_go_semantics() {
        for (input, expected) in [
            ("", "."),
            ("x.db", "."),
            ("a/b", "a"),
            ("a/b/", "a/b"),
            ("/x", "/"),
            ("/a//b/../c/d.db", "/a/c"),
            ("../x", ".."),
            ("a/../../x", ".."),
            ("/../x", "/"),
        ] {
            let got = go_dir(Path::new(input));
            assert_eq!(String::from_utf8(got).unwrap(), expected, "{input}");
        }
        assert_eq!(go_clean(b"/a/./b/../../.."), b"/");
        assert_eq!(go_clean(b"a/.."), b".");
    }

    #[test]
    fn errno_text_matches_the_go_error_table() {
        let error = std::io::Error::from_raw_os_error(ENOTDIR);
        assert_eq!(errno_text(&error), "not a directory");
        let error = std::io::Error::from_raw_os_error(ELOOP);
        assert_eq!(errno_text(&error), "too many levels of symbolic links");
        let error = std::io::Error::from_raw_os_error(13);
        assert_eq!(errno_text(&error), "permission denied");
    }

    /// The check is the open's walk without the creating: same verdict and
    /// text as `safe_mkdir_all`, and nothing is created.
    #[test]
    fn check_only_walk_matches_the_creating_walk_and_creates_nothing() {
        let root = std::env::temp_dir().join(format!(
            "symbrain-store-dir-check-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map_or(0, |elapsed| elapsed.as_nanos())
        ));
        std::fs::create_dir_all(root.join("real")).unwrap();
        std::fs::write(root.join("file"), b"x").unwrap();
        std::os::unix::fs::symlink(root.join("real"), root.join("link")).unwrap();
        let database = |relative: &str| root.join(relative).join("memory.db");
        for relative in [
            "real",
            "missing/below",
            "link",
            "link/sub",
            "link/..",
            "link/../real",
            "file",
            "file/below",
        ] {
            let path = database(relative);
            let checked = check_database_directory(&path);
            let created = safe_mkdir_all(&go_dir(&path));
            assert_eq!(checked, created, "{relative}");
            if relative == "missing/below" {
                assert!(root.join("missing/below").is_dir(), "creating walk creates");
            }
        }
        // Checking alone leaves a missing directory missing.
        let absent = root.join("never").join("memory.db");
        assert_eq!(check_database_directory(&absent), Ok(()));
        assert!(!root.join("never").exists());
        // Go cleans `link/..` away before the walk, so the symlink is never visited.
        assert_eq!(check_database_directory(&database("link/..")), Ok(()));
        let message = check_database_directory(&database("link/sub")).unwrap_err();
        assert!(
            message.ends_with("too many levels of symbolic links"),
            "{message}"
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn root_owned_symlink_is_trusted_but_user_owned_is_refused() {
        use std::os::unix::fs::MetadataExt;

        // macOS `/tmp` -> `private/tmp` is a root-owned system link.
        assert_eq!(std::fs::symlink_metadata("/tmp").unwrap().uid(), 0);
        let unique = format!("symbrain-store-dir-{}", std::process::id());
        let through = format!("/tmp/{unique}/nested");
        let real = std::path::PathBuf::from(format!("/private/tmp/{unique}"));
        let result = safe_mkdir_all(through.as_bytes());
        let created = real.join("nested").is_dir();
        let _ = std::fs::remove_dir_all(&real);
        assert_eq!(result, Ok(()));
        assert!(
            created,
            "directory created beneath the resolved link target"
        );

        let root = std::env::temp_dir().join(unique);
        std::fs::create_dir_all(root.join("real")).unwrap();
        std::os::unix::fs::symlink(root.join("real"), root.join("link")).unwrap();
        let refused = root.join("link/sub");
        let result = safe_mkdir_all(refused.as_os_str().as_encoded_bytes());
        let _ = std::fs::remove_dir_all(&root);
        let message = result.unwrap_err();
        assert!(
            message.ends_with("too many levels of symbolic links"),
            "{message}"
        );
    }
}
