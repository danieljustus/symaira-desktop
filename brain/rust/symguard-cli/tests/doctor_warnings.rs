//! The actual Brain compatibility adapter renders every doctor state natively.
use std::{fs, process::Command};
#[path = "support/raw_fixture_admission.rs"]
mod raw_fixture_admission;

#[path = "../../symbrain-cli/src/guard_cli.rs"]
#[expect(
    unused_imports,
    reason = "The exact Brain adapter also re-exports run_at_path, covered by raw_diagnostics"
)]
mod brain_adapter;

const ROLES: &[&str] = &["healthy", "semantic", "type", "discovery", "raw"];

fn config_path(directory: &std::path::Path, role: &str) -> std::path::PathBuf {
    if role == "raw" {
        use std::os::unix::ffi::OsStrExt;
        return directory.join(std::ffi::OsStr::from_bytes(b"owned-\xe2\x82<&>"));
    }
    directory.join("config.toml")
}

fn contains(haystack: &[u8], needle: &[u8]) -> bool {
    haystack
        .windows(needle.len())
        .any(|window| window == needle)
}

/// Runs inside the isolated child process for one role.
fn assert_child_role(role: &str) {
    let mut stdout = Vec::new();
    let mut stderr = Vec::new();
    let outcome = brain_adapter::run(&["doctor".into()], &mut stdout, &mut stderr);
    if role == "type" {
        // Go stops at the decoder error, before any undecoded-key warning.
        assert_eq!(outcome, Some(1), "stdout={stdout:?}, stderr={stderr:?}");
        assert!(stdout.starts_with(b"symguard doctor\n"));
        assert!(contains(
            &stdout,
            b"toml: a known field has an unsupported type"
        ));
        assert_eq!(stderr, [] as [u8; 0]);
    } else {
        assert_eq!(
            outcome,
            Some(u8::from(matches!(role, "semantic" | "discovery"))),
            "role {role}: stdout={stdout:?}, stderr={stderr:?}"
        );
        if role == "discovery" {
            assert!(contains(&stdout, b"error: discovery: cursor ("));
            assert!(contains(&stdout, b"): [unsupported] parse JSON: "));
        }
        assert!(stdout.starts_with(b"symguard doctor\n"));
        assert!(stderr.starts_with(b"config: warning: unknown key \"owned\" in "));
        assert!(!stderr.strip_suffix(b"\n").unwrap().contains(&b'\n'));
        if role == "raw" {
            assert!(stderr.windows(2).any(|bytes| bytes == b"\xe2\x82"));
        }
    }
}

#[test]
fn brain_doctor_warning_admission() {
    if let Ok(role) = std::env::var("OWNED_GUARD_WARNING_ROLE") {
        assert_child_role(&role);
        return;
    }
    let mut executed_roles = Vec::new();
    let mut unavailable_roles = Vec::new();
    for &role in ROLES {
        let root = tempfile::tempdir().unwrap();
        let home = root.path().join("home");
        let directory = home.join(".config/symguard");
        fs::create_dir_all(&directory).unwrap();
        let config = config_path(&directory, role);
        let text = match role {
            "semantic" => "owned=1\nsequence={enabled=true,threshold=1}\n",
            "type" => "owned=1\nsequence={enabled=\"bad\"}\n",
            _ => "owned=1\n",
        };
        let before_entries = raw_fixture_admission::entries(&directory);
        if let Err(error) = fs::write(&config, text) {
            if role == "raw" {
                raw_fixture_admission::record_failed_creation(
                    root,
                    &config,
                    raw_fixture_admission::Operation::ConfigWrite,
                    &error,
                    &before_entries,
                    raw_fixture_admission::Coverage {
                        requested: ROLES,
                        executed: &executed_roles,
                        unavailable: &["raw"],
                    },
                );
                unavailable_roles.push(role);
                continue;
            }
            panic!("owned config write failed: {error:?}");
        }
        if role == "discovery" {
            fs::create_dir_all(home.join(".cursor")).unwrap();
            fs::write(home.join(".cursor/mcp.json"), "{bad").unwrap();
        }
        let before = fs::metadata(&config).unwrap();
        let mut command = Command::new(std::env::current_exe().unwrap());
        command
            .args(["--exact", "brain_doctor_warning_admission", "--nocapture"])
            .env_clear()
            .env("OWNED_GUARD_WARNING_ROLE", role)
            .env("HOME", &home)
            .env("USERPROFILE", &home)
            .env("XDG_CONFIG_HOME", home.join(".config"))
            .env("XDG_DATA_HOME", root.path().join("data"))
            .env("XDG_CACHE_HOME", root.path().join("cache"))
            .env("SYMGUARD_CONFIG", &config)
            .env("PATH", "")
            .current_dir(root.path());
        for key in ["SystemRoot", "WINDIR", "TMP", "TEMP"] {
            if let Some(value) = std::env::var_os(key) {
                command.env(key, value);
            }
        }
        let child = command.output().unwrap();
        assert!(child.status.success(), "role {role}: {child:?}");
        assert_eq!(fs::read(&config).unwrap(), text.as_bytes());
        assert_eq!(
            fs::metadata(&config).unwrap().modified().unwrap(),
            before.modified().unwrap()
        );
        executed_roles.push(role);
    }
    raw_fixture_admission::assert_accounting(ROLES, &executed_roles, &unavailable_roles);
}
