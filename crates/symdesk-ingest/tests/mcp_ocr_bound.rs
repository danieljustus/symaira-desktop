//! The OCR of a document on the MCP import path has a time budget. A document
//! whose OCR does not return is stopped when the budget runs out, so a call
//! that is near its deadline does not wait for it.
use std::{
    fs,
    path::PathBuf,
    sync::{Arc, Mutex},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use symdesk_ingest::{
    Store,
    extract::Extraction,
    ocr::Context,
    paperless_run::{OCR_CEILING, OCR_FLOOR, mcp_ocr_budget},
    pipeline::{Engine, OcrBudget, Pipeline},
    writer::NoteWriter,
};

/// An OCR that does not return on its own: it runs until its context is done, as
/// the process runner kills its child then, or for twenty seconds at most.
#[derive(Default)]
struct SlowOcr {
    reasons: Mutex<Vec<String>>,
}

impl Engine for SlowOcr {
    fn extract(&self, ctx: &Context, _path: &str, _kind: &str) -> Result<Extraction, String> {
        let started = Instant::now();
        while ctx.err().is_none() && started.elapsed() < Duration::from_secs(20) {
            std::thread::sleep(Duration::from_millis(10));
        }
        let reason = ctx.err().unwrap_or("not stopped").to_owned();
        self.reasons.lock().expect("reasons").push(reason.clone());
        Err(reason)
    }
}

fn scratch(label: &str) -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let root = std::env::temp_dir().join(format!(
        "symingest-ocr-bound-{label}-{}-{nanos}",
        std::process::id()
    ));
    fs::create_dir_all(root.join("vault")).expect("vault");
    fs::create_dir_all(root.join("archive")).expect("archive");
    root
}

/// The MCP budget: the time left to the deadline, capped at ten minutes and
/// raised to one minute.
#[test]
fn the_mcp_budget_is_at_most_ten_minutes_and_at_least_one() {
    assert_eq!(OCR_CEILING, Duration::from_secs(600));
    assert_eq!(OCR_FLOOR, Duration::from_secs(60));
    let now = Instant::now();
    let budget_for = |left_seconds: u64| mcp_ocr_budget(now + Duration::from_secs(left_seconds));
    assert_eq!(budget_for(3600).bound_at(now), Duration::from_secs(600));
    assert_eq!(budget_for(300).bound_at(now), Duration::from_secs(300));
    assert_eq!(budget_for(30).bound_at(now), Duration::from_secs(60));
    assert_eq!(budget_for(0).bound_at(now), Duration::from_secs(60));
}

/// The pipeline passes the budget to the OCR as its context: a slow OCR is
/// stopped at the budget, and the document fails with the deadline error.
#[test]
fn an_ocr_that_does_not_return_is_stopped_at_its_budget() {
    let root = scratch("stop");
    let vault = root.join("vault");
    let store = Store::open(&root.join("docs.db")).expect("store");
    let mut pipeline = Pipeline::new(
        Arc::new(Mutex::new(store)),
        NoteWriter::new(vault.to_str().expect("utf-8 vault")),
    );
    pipeline.archive_dir = root.join("archive").to_string_lossy().into_owned();
    let engine = Arc::new(SlowOcr::default());
    pipeline.engine = Some(engine.clone());
    pipeline.ocr_budget = Some(OcrBudget {
        ceiling: OCR_CEILING,
        floor: Duration::from_secs(1),
        deadline: Instant::now(),
    });
    let source = root.join("scan.png");
    let mut png = b"\x89PNG\r\n\x1a\n".to_vec();
    png.extend_from_slice(&[0_u8; 64]);
    fs::write(&source, png).expect("scan");

    let started = Instant::now();
    let result = pipeline.ingest(source.to_str().expect("utf-8 source"), None);
    let elapsed = started.elapsed();
    assert!(result.is_err(), "the document failed");
    assert!(
        elapsed < Duration::from_secs(10),
        "the OCR ran for {elapsed:?} against a one-second budget"
    );
    let reasons = engine.reasons.lock().expect("reasons").clone();
    assert_eq!(reasons, ["context deadline exceeded"]);
    let _ = fs::remove_dir_all(root);
}
