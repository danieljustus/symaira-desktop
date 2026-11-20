//! The Ollama vision engine on the MCP import path respects the time budget of
//! its document. A request that gets no answer is cut off at the deadline of the
//! context, not after the engine's five-minute default.
#![cfg(unix)]
#![deny(unsafe_code)]

use std::{
    fs,
    io::ErrorKind,
    net::TcpListener,
    path::PathBuf,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    thread::JoinHandle,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use symdesk_ingest::{
    ocr::{Context, KIND_PNG, Runner},
    vlm::VlmRunner,
};

/// A loopback server that accepts connections and never answers. It returns
/// whether it received a connection once `stop` is set.
fn silent_ollama() -> (String, Arc<AtomicBool>, JoinHandle<bool>) {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind a loopback port");
    listener
        .set_nonblocking(true)
        .expect("non-blocking listener");
    let port = listener.local_addr().expect("local address").port();
    let stop = Arc::new(AtomicBool::new(false));
    let flag = Arc::clone(&stop);
    let server = std::thread::spawn(move || {
        let mut held = Vec::new();
        let mut received = false;
        while !flag.load(Ordering::SeqCst) {
            match listener.accept() {
                Ok((stream, _)) => {
                    received = true;
                    held.push(stream);
                }
                Err(error) if error.kind() == ErrorKind::WouldBlock => {
                    std::thread::sleep(Duration::from_millis(20));
                }
                Err(_) => break,
            }
        }
        received
    });
    (format!("http://127.0.0.1:{port}"), stop, server)
}

fn image_in_scratch(label: &str) -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let dir = std::env::temp_dir().join(format!(
        "symdesk-vlm-deadline-{label}-{}-{nanos}",
        std::process::id()
    ));
    fs::create_dir_all(&dir).expect("scratch directory");
    let path = dir.join("scan.png");
    fs::write(
        &path,
        b"\x89PNG\r\n\x1a\n not a real image, the engine never decodes it",
    )
    .expect("image");
    path
}

/// The vision request of a document with a two-second budget returns about when
/// the budget ends. The fallback has no time left, so the call fails.
#[test]
fn a_vision_request_waits_no_longer_than_its_context_deadline() {
    let (base_url, stop, server) = silent_ollama();
    let image = image_in_scratch("silent");
    let fallback = Runner::new(
        "/nonexistent/symdesk-tesseract",
        "/nonexistent/symdesk-pdftoppm",
        "/nonexistent/symdesk-sips",
        "eng",
    );
    let runner = VlmRunner::new(&base_url, "fake-vision", "eng", Some(fallback));
    let ctx = Context::background().with_timeout(Duration::from_secs(2));

    let started = Instant::now();
    let result = runner.extract(&ctx, image.to_str().expect("utf-8 path"), KIND_PNG);
    let elapsed = started.elapsed();

    stop.store(true, Ordering::SeqCst);
    let received = server.join().expect("the fake Ollama server");
    let _ = fs::remove_dir_all(image.parent().expect("scratch dir"));

    assert!(received, "the request reached the fake Ollama server");
    let error = result.expect_err("an engine that never answers fails the document");
    assert!(error.contains("vlm ocr failed"), "{error}");
    assert!(
        elapsed < Duration::from_secs(15),
        "the vision request waited {elapsed:?} against a two-second deadline"
    );
}
