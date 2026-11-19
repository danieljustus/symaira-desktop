//! Managed copies of cores that now ship with the product (`symdesk`,
//! `symbrowse`). Older `symbrain setup` runs downloaded them into
//! `~/.symaira/bin`; doctor names the copy that wins over them and prints the
//! removal command. It never deletes anything.

use std::fs;
use std::path::{Path, PathBuf};

use symbrain_managed::{
    SupersededCore, is_verified_source_build, read_provenance, sidecar_is_stale, superseded_cores,
};

use super::doctor_types::SupersededCoreCheck;

pub(super) fn check_superseded_cores(managed_dir: &Path) -> Vec<SupersededCoreCheck> {
    let Ok(table) = superseded_cores() else {
        return Vec::new();
    };
    let executable_dir = std::env::current_exe()
        .ok()
        .and_then(|path| path.canonicalize().ok())
        .and_then(|path| path.parent().map(Path::to_path_buf));
    table
        .iter()
        .filter_map(|core| {
            let path = managed_dir.join(&core.binary);
            fs::symlink_metadata(&path)
                .ok()
                .filter(|metadata| metadata.file_type().is_file())?;
            // `setup --from-source` builds are intentional and win in lookup; the
            // check is the one the lookup applies, so the two cannot disagree.
            if is_verified_source_build(managed_dir, &core.binary) {
                return None;
            }
            let winner = symbrain_broker::discover_outside_managed(&core.binary);
            Some(describe(
                core,
                managed_dir,
                &path,
                winner,
                executable_dir.as_deref(),
            ))
        })
        .collect()
}

/// One stderr line per leftover managed copy, for `symbrain setup` and
/// `symbrain doctor --fix` (`command` names the caller). The copy is never
/// touched; plain `symbrain doctor` prints the same removal command.
pub(crate) fn leftover_notes(managed_dir: &Path, command: &str) -> Vec<String> {
    check_superseded_cores(managed_dir)
        .into_iter()
        .map(|core| {
            if core.superseded {
                format!(
                    "{command}: leftover managed copy {} is superseded by {} ({}) and is no longer updated; it was left in place, remove it with: {}",
                    core.path, core.winner, core.winner_origin, core.remove_command
                )
            } else {
                format!(
                    "{command}: leftover managed copy {} is no longer updated and no shipped {} was found; install it with `{}`, then remove this copy",
                    core.path, core.name, core.install_hint
                )
            }
        })
        .collect()
}

fn describe(
    core: &SupersededCore,
    managed_dir: &Path,
    managed_copy: &Path,
    winner: Option<PathBuf>,
    executable_dir: Option<&Path>,
) -> SupersededCoreCheck {
    let sidecar = managed_dir.join(format!("{}.provenance.json", core.binary));
    let mut check = SupersededCoreCheck {
        name: core.binary.clone(),
        path: managed_copy.display().to_string(),
        superseded: winner.is_some(),
        winner: String::new(),
        winner_origin: String::new(),
        remove_command: String::new(),
        install_hint: String::new(),
        // A source-build sidecar that no longer matches its binary is why such
        // a copy is listed at all, so say it here: this section replaces the
        // module row that would otherwise carry the flag.
        provenance_stale: read_provenance(managed_dir, &core.binary)
            .ok()
            .flatten()
            .is_some_and(|record| {
                sidecar_is_stale(managed_dir, &core.binary, &record.binary_sha256)
            }),
    };
    match winner {
        Some(winner) => {
            check.winner_origin = if winner.parent() == executable_dir {
                "bundled beside symbrain"
            } else {
                "PATH"
            }
            .to_string();
            check.winner = winner.display().to_string();
            let mut files = vec![shell_quote(&managed_copy.display().to_string())];
            if fs::symlink_metadata(&sidecar).is_ok() {
                files.push(shell_quote(&sidecar.display().to_string()));
            }
            check.remove_command = format!("rm -f {}", files.join(" "));
        }
        None => {
            check.install_hint = format!("brew install danieljustus/tap/{}", core.homebrew_formula);
        }
    }
    check
}

/// POSIX single-quote quoting, so a path with spaces stays one argument.
fn shell_quote(text: &str) -> String {
    if !text.is_empty()
        && text
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b"/._-+@:%".contains(&byte))
    {
        return text.to_string();
    }
    format!("'{}'", text.replace('\'', "'\\''"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn core(binary: &str, formula: &str) -> SupersededCore {
        SupersededCore {
            binary: binary.to_string(),
            ships_with: "symbrain".to_string(),
            homebrew_formula: formula.to_string(),
        }
    }

    #[test]
    fn a_winner_beside_symbrain_is_named_with_its_removal_command() {
        let dir = tempfile::tempdir().unwrap();
        let managed = dir.path().join("managed");
        fs::create_dir_all(&managed).unwrap();
        let copy = managed.join("symbrowse");
        fs::write(&copy, b"old").unwrap();
        fs::write(managed.join("symbrowse.provenance.json"), b"{}").unwrap();
        let bundle = dir.path().join("bundle");
        let check = describe(
            &core("symbrowse", "symbrain"),
            &managed,
            &copy,
            Some(bundle.join("symbrowse")),
            Some(&bundle),
        );
        assert!(check.superseded);
        assert_eq!(check.winner_origin, "bundled beside symbrain");
        assert_eq!(
            check.remove_command,
            format!(
                "rm -f {} {}",
                copy.display(),
                managed.join("symbrowse.provenance.json").display()
            )
        );
        assert!(check.install_hint.is_empty());
    }

    #[test]
    fn without_a_winner_the_copy_is_kept_and_homebrew_is_suggested() {
        let dir = tempfile::tempdir().unwrap();
        let copy = dir.path().join("symdesk");
        fs::write(&copy, b"old").unwrap();
        let check = describe(&core("symdesk", "symdesk"), dir.path(), &copy, None, None);
        assert!(!check.superseded);
        assert!(check.remove_command.is_empty());
        assert_eq!(check.install_hint, "brew install danieljustus/tap/symdesk");
    }

    #[test]
    fn paths_with_spaces_and_quotes_stay_one_argument() {
        assert_eq!(
            shell_quote("/home/a/.symaira/bin/symdesk"),
            "/home/a/.symaira/bin/symdesk"
        );
        assert_eq!(shell_quote("/home/a b/it's"), "'/home/a b/it'\\''s'");
    }
}
