//! An OCR child that times out takes the helpers it started with it. The helpers
//! here inherit the output pipes, so a reader that waited for their end of the
//! pipes would hold the call past its bound. The fake tesseract writes its own pid
//! (also its process group id) and the pid of the `sleep` it starts to files, so a
//! survivor is found by pid and by group with `ps`, whatever its command line says.
#![cfg(unix)]
#![deny(unsafe_code)]

use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    process::Command,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use symdesk_ingest::ocr::{Context, KIND_PNG, Runner};

#[path = "../../test-support/escape_group.rs"]
mod escape_group;

fn scratch(label: &str) -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let dir = std::env::temp_dir().join(format!(
        "symdesk-ocr-group-{label}-{}-{nanos}",
        std::process::id()
    ));
    fs::create_dir_all(&dir).expect("scratch directory");
    dir
}

/// A fake tesseract. It answers the language list at once. For an OCR it records
/// its pid in `<dir>/wrapper.pid`, runs `helper` in the background and waits for
/// it, so the wrapper is not exec'ed and the helper keeps the output pipes open.
fn fake_tesseract(dir: &Path, helper: &str) -> PathBuf {
    let path = dir.join("tesseract");
    let script = format!(
        "#!/bin/sh\n\
         if [ \"$1\" = \"--list-langs\" ]; then\n\
           printf 'List of available languages (2):\\neng\\ndeu\\n'\n\
           exit 0\n\
         fi\n\
         echo $$ > '{dir}/wrapper.pid'\n\
         {helper} &\n\
         wait\n",
        dir = dir.display()
    );
    fs::write(&path, script).expect("fake tesseract");
    fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).expect("executable");
    path
}

/// A helper shell that starts a `sleep` and records the `sleep`'s pid in
/// `<dir>/sleep.pid`.
fn sleeper(dir: &Path) -> String {
    format!(
        "sh -c 'sleep 60 & echo $! > \"{}/sleep.pid\"; wait'",
        dir.display()
    )
}

fn pid_of(dir: &Path, name: &str) -> u32 {
    fs::read_to_string(dir.join(name))
        .unwrap_or_else(|error| panic!("the fake OCR child never started ({name}): {error}"))
        .trim()
        .parse()
        .expect("a pid")
}

/// What is left of the fake OCR child: the wrapper, its `sleep` and every
/// process of the wrapper's group.
fn survivors(wrapper: u32, sleep: u32) -> Vec<String> {
    let output = Command::new("ps")
        .args(["-A", "-o", "pid=,pgid=,command="])
        .output()
        .expect("ps");
    String::from_utf8_lossy(&output.stdout)
        .lines()
        .filter(|line| {
            let mut fields = line.split_whitespace();
            let pid = fields.next().and_then(|f| f.parse::<u32>().ok());
            let group = fields.next().and_then(|f| f.parse::<u32>().ok());
            pid == Some(wrapper) || pid == Some(sleep) || group == Some(wrapper)
        })
        .map(str::to_owned)
        .collect()
}

/// The process group of `pid`, `None` when the process is gone.
fn group_of(pid: u32) -> Option<u32> {
    let output = Command::new("ps")
        .args(["-p", &pid.to_string(), "-o", "pgid="])
        .output()
        .expect("ps");
    String::from_utf8_lossy(&output.stdout).trim().parse().ok()
}

/// Kills the group of the fake OCR child (the wrapper's pid is its group id).
fn clean_up_group(wrapper: u32) {
    let _ = Command::new("kill")
        .args(["-KILL", "--", &format!("-{wrapper}")])
        .stderr(std::process::Stdio::null())
        .status();
}

fn image(dir: &Path) -> PathBuf {
    let path = dir.join("scan.png");
    fs::write(&path, b"\x89PNG\r\n\x1a\n not a real image").expect("image");
    path
}

/// The OCR returns about when its one-second bound ends, and no process of the
/// child's group survives: the wrapper and its helper are gone.
#[test]
fn a_timed_out_ocr_takes_its_helpers_with_it() {
    let root = scratch("group");
    let tesseract = fake_tesseract(&root, &sleeper(&root));
    let runner = Runner::new(
        tesseract.to_str().expect("utf-8 path"),
        "/nonexistent/symdesk-pdftoppm",
        "/nonexistent/symdesk-sips",
        "eng",
    );
    let source = image(&root);
    let ctx = Context::background().with_timeout(Duration::from_secs(1));

    let started = Instant::now();
    let result = runner.extract(&ctx, source.to_str().expect("utf-8 path"), KIND_PNG);
    let elapsed = started.elapsed();

    let (wrapper, sleep) = (pid_of(&root, "wrapper.pid"), pid_of(&root, "sleep.pid"));
    let mut left = survivors(wrapper, sleep);
    let until = Instant::now() + Duration::from_secs(5);
    while !left.is_empty() && Instant::now() < until {
        std::thread::sleep(Duration::from_millis(50));
        left = survivors(wrapper, sleep);
    }
    clean_up_group(wrapper);
    let _ = fs::remove_dir_all(&root);

    assert!(result.is_err(), "the OCR of a timed-out child fails");
    assert!(
        elapsed < Duration::from_secs(6),
        "the OCR returned after {elapsed:?} against a one-second bound"
    );
    assert_eq!(
        left,
        Vec::<String>::new(),
        "a process of the group survived"
    );
}

/// A helper that leaves the group and keeps the output pipes open is not waited for
/// past the grace of the readers: the call still returns near its bound. The helper
/// is a shell that puts its `sleep` into a process group of its own
/// (`crates/test-support/escape_group.rs`: bash's job control, else `setsid`), so
/// the test never skips.
#[test]
fn a_helper_that_leaves_the_group_does_not_hold_the_call() {
    let root = scratch("escape");
    let escaped = escape_group::install(&root, 60, "escaped.pid");
    let tesseract = fake_tesseract(&root, &format!("'{}'", escaped.display()));
    let runner = Runner::new(
        tesseract.to_str().expect("utf-8 path"),
        "/nonexistent/symdesk-pdftoppm",
        "/nonexistent/symdesk-sips",
        "eng",
    );
    let source = image(&root);
    let ctx = Context::background().with_timeout(Duration::from_secs(1));

    let started = Instant::now();
    let result = runner.extract(&ctx, source.to_str().expect("utf-8 path"), KIND_PNG);
    let elapsed = started.elapsed();

    // The `sleep` left the child's group, so the group kill did not reach it: it is
    // still there, in a group of its own, and this test removes it.
    let (wrapper, escaped_sleep) = (pid_of(&root, "wrapper.pid"), pid_of(&root, "escaped.pid"));
    let escaped_group = group_of(escaped_sleep);
    clean_up_group(escaped_sleep);
    clean_up_group(wrapper);
    let _ = fs::remove_dir_all(&root);

    assert!(result.is_err(), "the OCR of a timed-out child fails");
    assert!(
        matches!(escaped_group, Some(group) if group != wrapper),
        "the helper's sleep was expected to survive outside the child's group: \
         group {escaped_group:?} of pid {escaped_sleep}, child group {wrapper}"
    );
    assert!(
        elapsed < Duration::from_secs(8),
        "the readers held the call for {elapsed:?} after a one-second bound"
    );
}
