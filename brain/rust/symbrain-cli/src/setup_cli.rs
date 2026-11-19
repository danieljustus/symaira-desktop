use std::collections::BTreeMap;
use std::ffi::OsString;
use std::io::Write;

use serde::Serialize;
use symbrain_core::exit;
use symbrain_managed::{
    GoText, InstallOutcome, Installer, Manifest, Platform, installed_version, versions_match,
};

#[path = "setup_config.rs"]
mod config;
pub(crate) use config::enabled_cores;

/// Optional cores setup would download: the config selection minus the
/// workers that ship beside `symbrain`, which are noted instead. The managed
/// manifest no longer lists any optional core, so what remains is not
/// downloaded either; that is noted only when no shipped copy exists at all
/// (neither beside `symbrain` nor on `PATH`), so a Homebrew install stays quiet.
fn installable_cores(
    stderr: &mut dyn Write,
) -> Result<BTreeMap<String, bool>, config::ConfigError> {
    let (remaining, bundled) = crate::bundled_workers::installable(enabled_cores()?);
    for binary in bundled {
        let module = binary.strip_prefix("sym").unwrap_or(&binary);
        let _ = writeln!(
            stderr,
            "symbrain setup: {binary} ships with symbrain and is not downloaded; modules.{module} is deprecated and no longer needed"
        );
    }
    for binary in remaining.keys() {
        if symbrain_broker::discover_outside_managed(binary).is_some() {
            continue;
        }
        let _ = writeln!(
            stderr,
            "symbrain setup: {binary} is not downloaded any more and was not found beside symbrain; it ships in the symbrain release (brew install danieljustus/tap/symbrain)"
        );
    }
    Ok(remaining)
}

/// Same selection for repair, without the note.
pub(crate) fn repairable_cores() -> Result<BTreeMap<String, bool>, config::ConfigError> {
    Ok(crate::bundled_workers::installable(enabled_cores()?).0)
}
pub(crate) use config::parse_go_bool;
#[path = "setup_args.rs"]
mod flags;
use flags::{SetupArgs, parse_args};

#[path = "setup_source.rs"]
mod source;

#[derive(Serialize)]
struct SetupReport {
    bin_dir: GoText,
    results: Vec<CoreResult>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    errors: Vec<GoText>,
}

impl SetupReport {
    fn new(bin_dir: &std::path::Path) -> Self {
        Self {
            bin_dir: symbrain_core::config::os_bytes(bin_dir.as_os_str())
                .into_owned()
                .into(),
            results: Vec::new(),
            errors: Vec::new(),
        }
    }
}

#[derive(Serialize)]
struct CoreResult {
    name: String,
    version: String,
    status: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<GoText>,
}

impl CoreResult {
    fn skipped(name: String, version: &str) -> Self {
        Self {
            name,
            version: version.to_owned(),
            status: "skipped",
            error: None,
        }
    }
}

pub fn run(args: &[OsString], stdout: &mut dyn Write, stderr: &mut dyn Write) -> u8 {
    run_with_stdout(args, stdout, stderr, false)
}

pub(crate) fn run_with_stdout(
    args: &[OsString],
    stdout: &mut dyn Write,
    stderr: &mut dyn Write,
    process_stdout: bool,
) -> u8 {
    let mut output = crate::stdio_output::Output::new(stdout, process_stdout);
    run_setup(args, &mut output, stderr)
}

fn run_setup(args: &[OsString], stdout: &mut dyn Write, stderr: &mut dyn Write) -> u8 {
    let parsed = match parse_args(args, stderr) {
        Ok(args) => args,
        Err(code) => return code,
    };
    let home_label = "$HOME";
    let Some(bin_dir) = crate::managed_home::bin_dir() else {
        let _ = writeln!(
            stderr,
            "symbrain setup: managed: cannot determine home directory: {home_label} is not defined"
        );
        return exit::GENERIC;
    };
    if !parsed.from_source.is_empty() {
        if parsed.fix || parsed.allow_unsigned {
            let _ = writeln!(
                stderr,
                "symbrain setup: --from-source cannot be combined with --fix or --allow-unsigned"
            );
            return exit::USAGE;
        }
        return source::run(
            &bin_dir,
            &parsed.from_source,
            &parsed.modules,
            parsed.json,
            stdout,
            stderr,
        );
    }
    for note in crate::doctor_cli::doctor_superseded::leftover_notes(&bin_dir, "symbrain setup") {
        let _ = writeln!(stderr, "{note}");
    }
    if !parsed.modules.is_empty() {
        // Browse, Operate and Scope ship with symbrain; without --from-source
        // there is nothing to select, so the flag is accepted and ignored.
        let _ = writeln!(
            stderr,
            "symbrain setup: --modules is deprecated and has no effect without --from-source: browse, operate and scope ship with symbrain"
        );
    }
    let manifest = match Manifest::load_embedded() {
        Ok(manifest) => manifest,
        Err(error) => {
            let prefix = if parsed.fix {
                "symbrain setup --fix"
            } else {
                "symbrain setup"
            };
            let _ = writeln!(stderr, "{prefix}: {error}");
            return exit::GENERIC;
        }
    };
    let enabled = match installable_cores(stderr) {
        Ok(enabled) => enabled,
        Err(error) => {
            let prefix = if parsed.fix {
                "symbrain setup --fix"
            } else {
                "symbrain setup"
            };
            // Go prints `%v` of the CLIError and exits with its NoInput code.
            let _ = write!(stderr, "{prefix}: ");
            let _ = stderr.write_all(error.as_ref());
            let _ = writeln!(stderr);
            return exit::NO_INPUT;
        }
    };
    if parsed.fix {
        run_fix(&manifest, &bin_dir, &parsed, &enabled, stdout, stderr)
    } else {
        run_install(
            &manifest,
            &bin_dir,
            parsed.json,
            parsed.allow_unsigned,
            &enabled,
            stdout,
            stderr,
        )
    }
}

fn run_install(
    manifest: &Manifest,
    bin_dir: &std::path::Path,
    json: bool,
    allow_unsigned: bool,
    enabled: &BTreeMap<String, bool>,
    stdout: &mut dyn Write,
    stderr: &mut dyn Write,
) -> u8 {
    let platform = match Platform::current() {
        Ok(platform) => platform,
        Err(error) => {
            let _ = writeln!(stderr, "symbrain setup: {error}");
            return exit::GENERIC;
        }
    };
    let installer = match Installer::new(bin_dir, allow_unsigned) {
        Ok(installer) => installer,
        Err(error) => {
            let _ = writeln!(stderr, "symbrain setup: {error}");
            return exit::GENERIC;
        }
    };
    let mut report = SetupReport::new(bin_dir);

    for (name, core) in manifest.active_cores(enabled) {
        if !core.supports_platform(platform.os) {
            report
                .results
                .push(CoreResult::skipped(name.clone(), &core.version));
            if !json {
                let _ = writeln!(
                    stdout,
                    "  -  {name} {} (unsupported platform)",
                    core.version
                );
            }
            continue;
        }
        match installer.install(&core, platform, stderr) {
            Ok(InstallOutcome::Installed) => {
                report.results.push(CoreResult {
                    name: name.clone(),
                    version: core.version.clone(),
                    status: "installed",
                    error: None,
                });
                if !json {
                    let _ = writeln!(stdout, "  ✓  {name} {}", core.version);
                }
            }
            Ok(InstallOutcome::SkippedPlatform) => unreachable!("checked above"),
            Err(error) => {
                let detail = error.into_go_text();
                report
                    .errors
                    .push(detail.clone().with_prefix(&format!("{name}: ")));
                report.results.push(CoreResult {
                    name: name.clone(),
                    version: core.version.clone(),
                    status: "error",
                    error: Some(detail.clone()),
                });
                if !json {
                    print_core_error(stderr, &name, &detail);
                }
            }
        }
    }

    if !json {
        let _ = stdout.write_all(b"\nInstalled to ");
        let _ = stdout.write_all(report.bin_dir.as_ref());
        let _ = writeln!(stdout);
    }
    finish(&report, json, "symbrain setup", stdout, stderr)
}

fn run_fix(
    manifest: &Manifest,
    bin_dir: &std::path::Path,
    parsed: &SetupArgs,
    enabled: &BTreeMap<String, bool>,
    stdout: &mut dyn Write,
    stderr: &mut dyn Write,
) -> u8 {
    let (json, allow_unsigned, force_release) =
        (parsed.json, parsed.allow_unsigned, parsed.force_release);
    let platform = match Platform::current() {
        Ok(platform) => platform,
        Err(error) => {
            let _ = writeln!(stderr, "symbrain setup --fix: {error}");
            return exit::GENERIC;
        }
    };
    let installer = match Installer::new(bin_dir, allow_unsigned) {
        Ok(installer) => installer,
        Err(error) => {
            let _ = writeln!(stderr, "symbrain setup --fix: {error}");
            return exit::GENERIC;
        }
    };
    let mut report = SetupReport::new(bin_dir);
    let mut fixed = 0;
    let mut skipped = 0;

    for (name, core) in manifest.active_cores(enabled) {
        if !core.supports_platform(platform.os) {
            skipped += 1;
            report
                .results
                .push(CoreResult::skipped(name.clone(), &core.version));
            if !json {
                let _ = writeln!(
                    stdout,
                    "  -  {name} {} (unsupported platform)",
                    core.version
                );
            }
            continue;
        }

        let existing = installed_version(bin_dir, &core.binary_name).unwrap_or_default();
        if versions_match(&existing, &core.version) {
            skipped += 1;
            report
                .results
                .push(CoreResult::skipped(name.clone(), &core.version));
            if !json {
                let _ = writeln!(stdout, "  ✓  {name} {existing} (already installed)");
            }
            continue;
        }

        if !force_release && symbrain_managed::is_brain_source_install(bin_dir, &core.binary_name) {
            skipped += 1;
            report
                .results
                .push(CoreResult::skipped(name.clone(), &core.version));
            if !json {
                let _ = writeln!(
                    stdout,
                    "  -  {name} {existing} (brain-source build; use --force-release to replace)"
                );
            }
            continue;
        }

        match installer.install(&core, platform, stderr) {
            Ok(InstallOutcome::Installed) => {
                fixed += 1;
                report.results.push(CoreResult {
                    name: name.clone(),
                    version: core.version.clone(),
                    status: "installed",
                    error: None,
                });
                if !json {
                    let _ = writeln!(stdout, "  ✓  {name} {} (repaired)", core.version);
                }
            }
            Ok(InstallOutcome::SkippedPlatform) => unreachable!("checked above"),
            Err(error) => {
                let detail = error.into_go_text();
                report
                    .errors
                    .push(detail.clone().with_prefix(&format!("{name}: ")));
                report.results.push(CoreResult {
                    name: name.clone(),
                    version: core.version.clone(),
                    status: "error",
                    error: Some(detail.clone()),
                });
                if !json {
                    print_core_error(stderr, &name, &detail);
                }
            }
        }
    }

    if !json {
        let _ = writeln!(stdout, "\n{fixed} fixed, {skipped} already correct");
    }
    finish(&report, json, "symbrain setup --fix", stdout, stderr)
}

fn print_core_error(stderr: &mut dyn Write, name: &str, error: &GoText) {
    let _ = write!(stderr, "  ✗  {name}: ");
    let _ = stderr.write_all(error.as_ref());
    let _ = writeln!(stderr);
}

fn finish(
    report: &SetupReport,
    json: bool,
    prefix: &str,
    stdout: &mut dyn Write,
    stderr: &mut dyn Write,
) -> u8 {
    if json {
        let result = crate::stdio_output::write_json(report, stdout);
        if let Err(error) = result {
            let _ = writeln!(
                stderr,
                "{prefix}: encode JSON: {}",
                crate::stdio_output::io_cause(&error)
            );
            return exit::GENERIC;
        }
    }
    if report.errors.is_empty() {
        exit::OK
    } else {
        exit::GENERIC
    }
}

#[cfg(test)]
#[path = "setup_json_tests.rs"]
mod json_tests;
