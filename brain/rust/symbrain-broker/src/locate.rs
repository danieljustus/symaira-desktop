//! Search order for child binaries.
//!
//! The built-in workers (and `symdesk`) ship in the same release as `symbrain`
//! (`symbrowse`, `symoperate` and `symscope` in its archive; `symdesk` from its
//! own Homebrew formula), so they are looked up next to the running executable
//! first (after resolving symlinks, which makes a Homebrew `bin/symbrain` link
//! land in the Cellar), then on `PATH` (where Homebrew links `symdesk`; empty and
//! relative `PATH` entries are skipped), and only as a last resort in the
//! managed directory (`~/.symaira/bin`): a copy left there by an older `symbrain
//! setup` must never shadow the shipped one. The one exception is a worker that
//! `symbrain setup --from-source` built there on purpose: its provenance sidecar
//! says `source = "brain-source"` and its `binary_sha256` still matches the
//! binary (`symbrain_managed::is_verified_source_build`, the check doctor uses
//! too); that explicit developer choice wins. Every other child (`symvault`,
//! foreign servers) keeps the managed directory ahead of `PATH`.

use std::path::{Path, PathBuf};

use symbrain_managed::is_verified_source_build;

use crate::client::find_in_dir;

/// Binaries that ship in the same release as `symbrain` and are therefore
/// found without the managed manifest: the workers its archive carries and
/// `symdesk`, which normally arrives on `PATH` from its own Homebrew formula.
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
    ///
    /// Empty and relative `PATH` entries resolve against the working directory,
    /// which an attacker-controlled project may own; they are skipped here.
    pub(crate) fn find_unmanaged(&self, binary: &str) -> Option<PathBuf> {
        self.executable_dir
            .iter()
            .chain(
                self.path_dirs
                    .iter()
                    .filter(|directory| directory.is_absolute()),
            )
            .filter(|directory| self.managed_dir.as_ref() != Some(*directory))
            .find_map(|directory| find_in_dir(directory, binary))
    }

    /// The managed copy of `binary` when `setup --from-source` built it there
    /// and its sidecar still matches the binary.
    fn managed_source_build(&self, binary: &str) -> Option<PathBuf> {
        let directory = self.managed_dir.as_ref()?;
        let path = find_in_dir(directory, binary)?;
        is_verified_source_build(directory, binary).then_some(path)
    }

    fn find_in_managed(&self, binary: &str) -> Option<PathBuf> {
        self.managed_dir
            .as_ref()
            .and_then(|directory| find_in_dir(directory, binary))
    }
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

    /// Publishes `binary` into the managed directory exactly as `symbrain setup
    /// --from-source` does (`symbrain_managed::install_source`).
    fn source_install(root: &Path, binary: &str) -> PathBuf {
        let origin = symbrain_managed::SourceOrigin {
            receiver_commit: "receiver123",
            module_dir: "browse",
            builder: b"native identity",
        };
        let managed = root.join("managed");
        symbrain_managed::install_source(&managed, binary, b"#!/bin/sh\nexit 0\n", origin)
            .expect("install_source");
        managed.join(binary)
    }

    #[test]
    fn a_sidecar_written_by_setup_from_source_wins_over_sibling_and_path() {
        for worker in BUNDLED_WORKERS {
            let root = tempfile::tempdir().expect("temp dir");
            let search = search(root.path());
            install(&root.path().join("exe"), worker);
            install(&root.path().join("path-a"), worker);
            let managed = source_install(root.path(), worker);
            assert_eq!(
                search.find(worker),
                Some(managed),
                "{worker}: an explicit --from-source build wins"
            );
        }
    }

    #[test]
    fn a_release_provenance_copy_is_a_stale_duplicate() {
        let root = tempfile::tempdir().expect("temp dir");
        let search = search(root.path());
        let beside = install(&root.path().join("exe"), "symbrowse");
        let managed = source_install(root.path(), "symbrowse");
        let sidecar = root.path().join("managed/symbrowse.provenance.json");
        let text = fs::read_to_string(&sidecar).expect("sidecar");
        fs::write(&sidecar, text.replace("brain-source", "release")).expect("rewrite");
        assert!(managed.exists());
        assert_eq!(search.find("symbrowse"), Some(beside));
    }

    #[test]
    fn a_source_build_whose_binary_no_longer_matches_its_sidecar_loses_to_the_sibling() {
        let root = tempfile::tempdir().expect("temp dir");
        let search = search(root.path());
        let beside = install(&root.path().join("exe"), "symbrowse");
        let managed = source_install(root.path(), "symbrowse");
        assert_eq!(search.find("symbrowse"), Some(managed.clone()));
        fs::write(&managed, "#!/bin/sh\necho swapped\n").expect("swap binary");
        assert_eq!(
            search.find("symbrowse"),
            Some(beside),
            "hash mismatch: fall through to the shipped copy"
        );
        fs::remove_file(root.path().join("exe/symbrowse")).expect("remove sibling");
        let on_path = install(&root.path().join("path-b"), "symbrowse");
        assert_eq!(search.find("symbrowse"), Some(on_path), "then PATH");
        fs::remove_file(root.path().join("path-b/symbrowse")).expect("remove path copy");
        assert_eq!(
            search.find("symbrowse"),
            Some(managed),
            "managed stays the last resort"
        );
    }

    #[test]
    fn a_symlinked_source_sidecar_does_not_make_a_source_build() {
        let root = tempfile::tempdir().expect("temp dir");
        let search = search(root.path());
        let beside = install(&root.path().join("exe"), "symbrowse");
        source_install(root.path(), "symbrowse");
        let sidecar = root.path().join("managed/symbrowse.provenance.json");
        let real = root.path().join("real-sidecar.json");
        fs::rename(&sidecar, &real).expect("move sidecar");
        symlink(&real, &sidecar).expect("symlink sidecar");
        assert_eq!(search.find("symbrowse"), Some(beside));
    }

    #[test]
    fn empty_and_relative_path_entries_are_not_searched() {
        let probe = format!("locate-probe-{}", std::process::id());
        let in_cwd = install(Path::new("."), &probe);
        let _cleanup = Remove(in_cwd);
        let relative = tempfile::tempdir_in(".").expect("relative temp dir");
        install(relative.path(), &probe);
        let root = tempfile::tempdir().expect("temp dir");
        let mut search = search(root.path());
        let relative_entry = PathBuf::from(relative.path().file_name().expect("directory name"));
        assert!(relative_entry.is_relative());
        search.path_dirs = vec![PathBuf::new(), relative_entry];
        assert_eq!(search.find_unmanaged(&probe), None);
        let absolute = install(&root.path().join("path-a"), &probe);
        search.path_dirs.push(root.path().join("path-a"));
        assert_eq!(search.find_unmanaged(&probe), Some(absolute));
    }

    struct Remove(PathBuf);

    impl Drop for Remove {
        fn drop(&mut self) {
            let _ = fs::remove_file(&self.0);
        }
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
