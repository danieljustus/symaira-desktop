//! An OCR child that times out takes the helpers it started with it. The helpers
//! here inherit the output pipes, so a reader that waited for their end of the
//! pipes would hold the call past its bound. Each helper's command line carries
//! a marker, so a survivor is found with `ps`.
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

fn marker_for(label: &str) -> String {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    format!("symdesk-ocr-probe-{label}-{}-{nanos}", std::process::id())
}

/// A fake tesseract. It answers the language list at once. For an OCR it runs
/// `helper` in the background and waits for it, so the wrapper is not exec'ed
/// and the helper keeps the output pipes open.
fn fake_tesseract(dir: &Path, helper: &str) -> PathBuf {
    let path = dir.join("tesseract");
    let script = format!(
        "#!/bin/sh\n\
         if [ \"$1\" = \"--list-langs\" ]; then\n\
           printf 'List of available languages (2):\\neng\\ndeu\\n'\n\
           exit 0\n\
         fi\n\
         {helper} &\n\
         wait\n"
    );
    fs::write(&path, script).expect("fake tesseract");
    fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).expect("executable");
    path
}

/// The processes whose command line carries `marker`.
fn survivors(marker: &str) -> Vec<String> {
    let output = Command::new("ps")
        .args(["-A", "-o", "command="])
        .output()
        .expect("ps");
    String::from_utf8_lossy(&output.stdout)
        .lines()
        .filter(|line| line.contains(marker))
        .map(str::to_owned)
        .collect()
}

/// Kills what a failing test left behind, so no probe process outlives the run.
fn clean_up(marker: &str) {
    let _ = Command::new("pkill").args(["-f", marker]).status();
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
    let marker = marker_for("group");
    let tesseract = fake_tesseract(&root, &format!("sh -c 'sleep 60; :' {marker}"));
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

    let mut left = survivors(&marker);
    let until = Instant::now() + Duration::from_secs(5);
    while !left.is_empty() && Instant::now() < until {
        std::thread::sleep(Duration::from_millis(50));
        left = survivors(&marker);
    }
    clean_up(&marker);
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

/// A helper that leaves the group (`setsid`) and keeps a pipe open is not waited
/// for past the grace of the readers: the call still returns near its bound.
#[test]
fn a_helper_that_leaves_the_group_does_not_hold_the_call() {
    if !Path::new("/usr/bin/perl").exists() {
        return;
    }
    let root = scratch("escape");
    let marker = marker_for("escape");
    let helper = format!(
        "/usr/bin/perl -MPOSIX -e 'setsid(); system(\"sh\", \"-c\", \"sleep 60; :\", $ARGV[0])' {marker}"
    );
    let tesseract = fake_tesseract(&root, &helper);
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

    clean_up(&marker);
    let _ = fs::remove_dir_all(&root);

    assert!(result.is_err(), "the OCR of a timed-out child fails");
    assert!(
        elapsed < Duration::from_secs(8),
        "the readers held the call for {elapsed:?} after a one-second bound"
    );
}
