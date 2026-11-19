//! Search order for child binaries.
//!
//! The built-in workers (and `symdesk`) ship in the same release as `symbrain`, so they
//! are looked up next to the running executable first (after resolving
//! symlinks, which makes a Homebrew `bin/symbrain` link land in the Cellar),
//! then on `PATH` (Homebrew), and only as a last resort in the managed
//! directory (`~/.symaira/bin`): a copy left there by an older `symbrain
//! setup` must never shadow the shipped one. The one exception is a worker
//! that `symbrain setup --from-source` built there on purpose (provenance
//! sidecar `source = "brain-source"`): that explicit developer choice wins. Every other child (`symvault`,
//! foreign servers) keeps the managed directory ahead of `PATH`.

use std::path::{Path, PathBuf};

use crate::client::find_in_dir;

/// Binaries that ship in the same release as `symbrain` and are therefore
/// found without the managed manifest: the workers its archive carries and
/// `symdesk`, which Homebrew (or an unpacked Desktop archive) puts next to it
/// or on `PATH`.
const BUNDLED_WORKERS: [&str; 4] = ["symbrowse", "symoperate", "symscope", "symdesk"];

/// The directories a lookup may consult. The executable directory only applies
/// to bundled workers; `managed_dir` ranks after `PATH` for them and before
/// `PATH` for every other child.
pub(crate) struct Search {
    pub(crate) executable_dir: Option<PathBuf>,
    pub(crate) managed_dir: Option<PathBuf>,
    pub(crate) path_dirs: Vec<PathBuf>,
}

impl Search {
    pub(crate) fn from_environment() -> Self {
        Self {
            executable_dir: std::env::current_exe()
                .ok()
                .and_then(|executable| executable_dir_of(&executable)),
            managed_dir: std::env::var_os("HOME")
                .map(|home| PathBuf::from(home).join(".symaira").join("bin")),
            path_dirs: std::env::var_os("PATH")
                .map(|paths| std::env::split_paths(&paths).collect())
                .unwrap_or_default(),
        }
    }

    /// First usable executable named `binary`, searching in the documented order.
    pub(crate) fn find(&self, binary: &str) -> Option<PathBuf> {
        if BUNDLED_WORKERS.contains(&binary) {
            return self
                .managed_source_build(binary)
                .or_else(|| self.find_unmanaged(binary))
                .or_else(|| self.find_in_managed(binary));
        }
        self.find_in_managed(binary).or_else(|| {
            self.path_dirs
                .iter()
                .find_map(|directory| find_in_dir(directory, binary))
        })
    }

    /// First usable `binary` beside the running executable, then on `PATH`,
    /// ignoring the managed directory (also when it is itself on `PATH`).
    /// This is the copy that wins over a stale managed duplicate.
    pub(crate) fn find_unmanaged(&self, binary: &str) -> Option<PathBuf> {
        self.executable_dir
            .iter()
            .filter(|directory| self.managed_dir.as_ref() != Some(*directory))
            .chain(
                self.path_dirs
                    .iter()
                    .filter(|directory| self.managed_dir.as_ref() != Some(*directory)),
            )
            .find_map(|directory| find_in_dir(directory, binary))
    }

    /// The managed copy of `binary` when `setup --from-source` built it there.
    fn managed_source_build(&self, binary: &str) -> Option<PathBuf> {
        let directory = self.managed_dir.as_ref()?;
        let path = find_in_dir(directory, binary)?;
        is_source_build(&directory.join(format!("{binary}.provenance.json"))).then_some(path)
    }

    fn find_in_managed(&self, binary: &str) -> Option<PathBuf> {
        self.managed_dir
            .as_ref()
            .and_then(|directory| find_in_dir(directory, binary))
    }
}

/// True when the provenance sidecar at `sidecar` records a source build.
fn is_source_build(sidecar: &Path) -> bool {
    const MAX_BYTES: u64 = 16 * 1024;
    let Ok(file) = std::fs::File::open(sidecar) else {
        return false;
    };
    let mut bytes = Vec::new();
    if std::io::Read::read_to_end(&mut std::io::Read::take(file, MAX_BYTES), &mut bytes).is_err() {
        return false;
    }
    serde_json::from_slice::<serde_json::Value>(&bytes)
        .is_ok_and(|record| record["source"] == "brain-source")
}

/// Directory that holds `executable` after resolving symlinks.
pub(crate) fn executable_dir_of(executable: &Path) -> Option<PathBuf> {
    executable
        .canonicalize()
        .ok()
        .and_then(|resolved| resolved.parent().map(Path::to_path_buf))
}

#[cfg(test)]
mod tests {
    use std::fs;
    use std::os::unix::fs::{PermissionsExt, symlink};

    use super::*;

    fn install(directory: &Path, name: &str) -> PathBuf {
        fs::create_dir_all(directory).expect("create directory");
        let path = directory.join(name);
        fs::write(&path, "#!/bin/sh\n").expect("write binary");
        fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).expect("chmod");
        path
    }

    fn search(root: &Path) -> Search {
        Search {
            executable_dir: Some(root.join("exe")),
            managed_dir: Some(root.join("managed")),
            path_dirs: vec![root.join("path-a"), root.join("path-b")],
        }
    }

    #[test]
    fn bundled_workers_prefer_the_executable_directory_then_path_then_managed() {
        for worker in BUNDLED_WORKERS {
            let root = tempfile::tempdir().expect("temp dir");
            let search = search(root.path());
            let managed = install(&root.path().join("managed"), worker);
            assert_eq!(
                search.find(worker),
                Some(managed),
                "{worker}: managed is the last resort"
            );
            let on_path = install(&root.path().join("path-b"), worker);
            assert_eq!(
                search.find(worker),
                Some(on_path),
                "{worker}: PATH beats a stale managed copy"
            );
            let beside = install(&root.path().join("exe"), worker);
            assert_eq!(search.find(worker), Some(beside), "{worker}: exe dir first");
        }
    }

    #[test]
    fn a_managed_directory_on_path_does_not_outrank_other_path_entries() {
        let root = tempfile::tempdir().expect("temp dir");
        let mut search = search(root.path());
        search.path_dirs.insert(0, root.path().join("managed"));
        install(&root.path().join("managed"), "symbrowse");
        let homebrew = install(&root.path().join("path-b"), "symbrowse");
        assert_eq!(search.find("symbrowse"), Some(homebrew.clone()));
        assert_eq!(search.find_unmanaged("symbrowse"), Some(homebrew));
    }

    #[test]
    fn unmanaged_lookup_ignores_the_managed_copy_for_any_binary() {
        let root = tempfile::tempdir().expect("temp dir");
        let search = search(root.path());
        install(&root.path().join("managed"), "symdesk");
        assert_eq!(search.find_unmanaged("symdesk"), None);
        let beside = install(&root.path().join("exe"), "symdesk");
        assert_eq!(search.find_unmanaged("symdesk"), Some(beside));
    }

    #[test]
    fn a_source_built_managed_worker_is_an_explicit_choice_and_wins() {
        let root = tempfile::tempdir().expect("temp dir");
        let search = search(root.path());
        install(&root.path().join("exe"), "symbrowse");
        install(&root.path().join("path-a"), "symbrowse");
        let managed = install(&root.path().join("managed"), "symbrowse");
        fs::write(
            root.path()
                .join("managed")
                .join("symbrowse.provenance.json"),
            r#"{"binary":"symbrowse","source":"brain-source"}"#,
        )
        .expect("sidecar");
        assert_eq!(search.find("symbrowse"), Some(managed));
        fs::write(
            root.path()
                .join("managed")
                .join("symbrowse.provenance.json"),
            r#"{"binary":"symbrowse","source":"release"}"#,
        )
        .expect("sidecar");
        assert_eq!(
            search.find("symbrowse"),
            Some(root.path().join("exe").join("symbrowse")),
            "a release-provenance copy is a stale duplicate"
        );
    }

    #[test]
    fn other_children_keep_managed_ahead_of_path() {
        let root = tempfile::tempdir().expect("temp dir");
        let search = search(root.path());
        install(&root.path().join("path-a"), "symvault");
        let managed = install(&root.path().join("managed"), "symvault");
        assert_eq!(search.find("symvault"), Some(managed));
    }

    #[test]
    fn falls_back_to_managed_when_nothing_else_has_the_worker() {
        let root = tempfile::tempdir().expect("temp dir");
        let search = search(root.path());
        install(&root.path().join("exe"), "unrelated");
        let on_path = install(&root.path().join("path-b"), "symscope");
        assert_eq!(search.find("symscope"), Some(on_path));
        assert_eq!(search.find("symoperate"), None);
        let managed = install(&root.path().join("managed"), "symoperate");
        assert_eq!(search.find("symoperate"), Some(managed));
    }

    #[test]
    fn path_entries_keep_their_order() {
        let root = tempfile::tempdir().expect("temp dir");
        let search = search(root.path());
        let first = install(&root.path().join("path-a"), "symbrowse");
        install(&root.path().join("path-b"), "symbrowse");
        assert_eq!(search.find("symbrowse"), Some(first));
    }

    #[test]
    fn other_children_ignore_the_executable_directory() {
        let root = tempfile::tempdir().expect("temp dir");
        let search = search(root.path());
        install(&root.path().join("exe"), "symvault");
        install(&root.path().join("exe"), "foreign-server");
        assert_eq!(search.find("symvault"), None);
        assert_eq!(search.find("foreign-server"), None);
        let on_path = install(&root.path().join("path-a"), "symvault");
        assert_eq!(search.find("symvault"), Some(on_path));
    }

    #[test]
    fn non_executable_files_next_to_the_executable_are_skipped() {
        let root = tempfile::tempdir().expect("temp dir");
        let search = search(root.path());
        let plain = root.path().join("exe").join("symbrowse");
        fs::create_dir_all(plain.parent().expect("parent")).expect("create");
        fs::write(&plain, "not executable").expect("write");
        let on_path = install(&root.path().join("path-a"), "symbrowse");
        assert_eq!(search.find("symbrowse"), Some(on_path));
    }

    #[test]
    fn a_symlinked_executable_resolves_into_its_real_directory() {
        let root = tempfile::tempdir().expect("temp dir");
        let cellar = root.path().join("Cellar").join("symbrain").join("bin");
        let real = install(&cellar, "symbrain");
        let sibling = install(&cellar, "symbrowse");
        let homebrew_bin = root.path().join("homebrew").join("bin");
        fs::create_dir_all(&homebrew_bin).expect("create bin");
        let link = homebrew_bin.join("symbrain");
        symlink(&real, &link).expect("symlink");

        let resolved = executable_dir_of(&link).expect("resolved directory");
        assert_eq!(resolved, cellar.canonicalize().expect("canonical cellar"));
        let search = Search {
            executable_dir: Some(resolved),
            managed_dir: None,
            path_dirs: vec![homebrew_bin],
        };
        assert_eq!(
            search
                .find("symbrowse")
                .map(|path| path.canonicalize().expect("canonical")),
            Some(sibling.canonicalize().expect("canonical sibling"))
        );
    }

    #[test]
    fn missing_executable_has_no_directory() {
        assert_eq!(executable_dir_of(Path::new("/nonexistent/symbrain")), None);
    }
}
