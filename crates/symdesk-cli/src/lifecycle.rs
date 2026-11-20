//! Process lifecycle shared by the long-running commands (`events`, `worker`,
//! `mcp`, and the commands that run OCR: `ingest`, `ingest reocr`, `mail fetch`,
//! `paperless migrate`, and `serve --local-worker` at its end): Go's `signal.Notify(SIGINT, SIGTERM)` and the stdin-EOF watcher of
//! `symdesk events`, plus Go's SIGPIPE rule.
//!
//! Go ends the process with `SIGPIPE` only when a write to file descriptor 1
//! or 2 fails with `EPIPE`; an externally delivered `SIGPIPE` is ignored. Rust
//! ignores the signal at startup, so [`die_by_sigpipe`] restores the default
//! action and raises the signal on exactly that write failure.
//!
//! The handler is a plain `extern "C"` function that only does atomic operations
//! (it records the signal number, raises the shutdown flag and counts the signal)
//! and writes one byte to a self-pipe, all async-signal-safe; waiters poll the pipe. Handlers are reset to the default by `exec`, so spawned children do
//! not inherit them.
#![allow(unsafe_code)]

#[cfg(unix)]
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicU32, Ordering};
use std::{
    io::{self, Read},
    time::Duration,
};

/// The effective user id: the owner of the files this process creates.
#[cfg(unix)]
pub(crate) fn effective_uid() -> u32 {
    // SAFETY: geteuid takes no arguments, has no preconditions and cannot fail.
    unsafe { libc::geteuid() }
}

#[cfg(unix)]
static SHUTDOWN: AtomicBool = AtomicBool::new(false);
#[cfg(unix)]
static WRITE_FD: AtomicI32 = AtomicI32::new(-1);
#[cfg(unix)]
static READ_FD: AtomicI32 = AtomicI32::new(-1);
#[cfg(unix)]
static LAST_SIGNAL: AtomicI32 = AtomicI32::new(0);
/// How many shutdown signals have arrived; a second one cuts the grace short.
#[cfg(unix)]
static SIGNALS: AtomicU32 = AtomicU32::new(0);

#[cfg(unix)]
extern "C" fn on_signal(signal: libc::c_int) {
    LAST_SIGNAL.store(signal, Ordering::SeqCst);
    SIGNALS.fetch_add(1, Ordering::SeqCst);
    SHUTDOWN.store(true, Ordering::SeqCst);
    let fd = WRITE_FD.load(Ordering::SeqCst);
    if fd >= 0 {
        let byte = 1_u8;
        // SAFETY: `write` is async-signal-safe and `fd` is the write end of
        // the self-pipe created in `install_shutdown_handlers`, which is never
        // closed. A full pipe (EAGAIN) is fine: the flag is already set.
        unsafe {
            libc::write(fd, (&raw const byte).cast(), 1);
        }
    }
}

/// Installs Go's `signal.Notify(SIGINT, SIGTERM)` equivalent. Idempotent.
#[cfg(unix)]
pub fn install_shutdown_handlers() -> io::Result<()> {
    if READ_FD.load(Ordering::SeqCst) >= 0 {
        return Ok(());
    }
    let mut fds = [0 as libc::c_int; 2];
    // SAFETY: `fds` is a valid two-element array for `pipe` to fill.
    if unsafe { libc::pipe(fds.as_mut_ptr()) } != 0 {
        return Err(io::Error::last_os_error());
    }
    for fd in fds {
        // SAFETY: `fd` is a descriptor just returned by `pipe`.
        unsafe {
            let flags = libc::fcntl(fd, libc::F_GETFL);
            libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK);
            libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC);
        }
    }
    READ_FD.store(fds[0], Ordering::SeqCst);
    WRITE_FD.store(fds[1], Ordering::SeqCst);
    for signal in [libc::SIGINT, libc::SIGTERM] {
        // SAFETY: `on_signal` is an `extern "C"` function that only performs
        // async-signal-safe operations.
        let previous =
            unsafe { libc::signal(signal, on_signal as *const () as libc::sighandler_t) };
        if previous == libc::SIG_ERR {
            return Err(io::Error::last_os_error());
        }
    }
    Ok(())
}

/// Whether SIGINT or SIGTERM was delivered since [`install_shutdown_handlers`].
#[cfg(unix)]
pub fn shutdown_requested() -> bool {
    SHUTDOWN.load(Ordering::SeqCst)
}

/// Blocks up to `timeout` for a shutdown signal; returns whether one arrived.
#[cfg(unix)]
pub fn wait_for_shutdown(timeout: Duration) -> bool {
    if shutdown_requested() {
        return true;
    }
    let fd = READ_FD.load(Ordering::SeqCst);
    if fd < 0 {
        std::thread::sleep(timeout);
        return shutdown_requested();
    }
    let mut poll = libc::pollfd {
        fd,
        events: libc::POLLIN,
        revents: 0,
    };
    let millis = libc::c_int::try_from(timeout.as_millis()).unwrap_or(libc::c_int::MAX);
    // SAFETY: `poll` points at one valid `pollfd`; EINTR (a delivered signal)
    // simply ends the wait early and the flag is re-read below.
    unsafe {
        libc::poll(&raw mut poll, 1, millis);
    }
    shutdown_requested()
}

/// How long a stopping command waits for its OCR children to be gone.
#[cfg(unix)]
const OCR_STOP_GRACE: Duration = Duration::from_secs(10);

/// Makes SIGINT and SIGTERM stop the OCR children, then the process.
///
/// Every OCR child leads a process group of its own (`symdesk_ingest::ocr`), so a
/// terminal's Ctrl-C reaches `symdesk` alone and nothing else would stop them. A
/// watcher thread waits for the signal, calls `on_signal` (to stop the command's
/// own work) and then [`exit_after_shutdown`]. A command whose main thread can end
/// first calls [`exit_if_shutdown_requested`] before it reports its result.
///
/// The watcher does not wait for the command's own work to notice `on_signal`: once
/// no OCR child is left (or the grace ends) the process dies by the signal, like the
/// default action Go's `symdesk mcp` has. Work that is not an OCR child (a download,
/// a half-written note) is abandoned at that point exactly as a plain `kill` would
/// abandon it; `on_signal` only lets the work that is still running see itself as
/// cancelled during that short window.
///
/// Every child started through `symdesk_ingest::ocr::run_process` is covered,
/// `magika` included. Children that are not (the vault helper, the barcode
/// `pdftoppm`) stay in the foreground group and still receive a terminal Ctrl-C,
/// but not a `kill` of `symdesk` alone; they are short-lived and neither holds a
/// temporary file.
#[cfg(unix)]
pub fn stop_ocr_on_shutdown(on_signal: impl FnOnce() + Send + 'static) -> io::Result<()> {
    install_shutdown_handlers()?;
    std::thread::spawn(move || {
        while !wait_for_shutdown(Duration::from_secs(3600)) {}
        // The command's own work first, so a document that the aborted OCR fails
        // is seen as cancelled rather than as failed.
        on_signal();
        exit_after_shutdown()
    });
    Ok(())
}

/// Stops every OCR child of this process and waits until none is left: cancels every
/// OCR run (each running child is killed with its group, none starts) and waits at
/// most [`OCR_STOP_GRACE`]. A second shutdown signal, when this process counts them
/// (see [`install_shutdown_handlers`]), ends the wait at once after a best-effort
/// kill of every OCR group.
///
/// `symdesk serve --local-worker` calls this when the server has stopped: the signal
/// handling of `serve` is the HTTP server's own graceful stop (recorded exit 0), which
/// does not wait for the worker thread, so without this its OCR child group would
/// outlive the process. The process is meant to exit afterwards; there is no way back
/// from [`symdesk_ingest::ocr::abort_all`].
#[cfg(unix)]
pub fn stop_ocr_children() {
    symdesk_ingest::ocr::abort_all();
    let until = std::time::Instant::now() + OCR_STOP_GRACE;
    while symdesk_ingest::ocr::children_running() > 0 && std::time::Instant::now() < until {
        if SIGNALS.load(Ordering::SeqCst) > 1 {
            // The user asked again: stop waiting. The groups are killed from here
            // rather than by their runs, which may be slow to notice.
            symdesk_ingest::ocr::kill_all_groups();
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}

/// Ends the process after a shutdown signal: [`stop_ocr_children`], then death BY the
/// last signal that arrived: the default action is restored and the signal raised
/// again, so the parent sees death by SIGINT or SIGTERM exactly as it does for Go,
/// which has no handler for `symdesk mcp` (`testdata/port/cli/signals-process.json`,
/// `mcp_idle_sigterm`).
#[cfg(unix)]
fn exit_after_shutdown() -> ! {
    stop_ocr_children();
    die_by_signal(LAST_SIGNAL.load(Ordering::SeqCst))
}

/// [`exit_after_shutdown`] when a shutdown signal has arrived, so that a command
/// that was stopped by it dies by the signal, not with its own error.
#[cfg(unix)]
pub fn exit_if_shutdown_requested() {
    if shutdown_requested() {
        exit_after_shutdown();
    }
}

/// Non-Unix builds start no OCR process group: nothing to stop.
#[cfg(not(unix))]
pub fn stop_ocr_children() {}

/// Non-Unix builds have no signals to handle: nothing to install.
#[cfg(not(unix))]
pub fn stop_ocr_on_shutdown(_on_signal: impl FnOnce() + Send + 'static) -> io::Result<()> {
    Ok(())
}

/// Non-Unix builds have no shutdown signal.
#[cfg(not(unix))]
pub fn exit_if_shutdown_requested() {}

/// Terminates the process the way a failed write to descriptor 1 or 2 does in
/// Go: default `SIGPIPE` action, no output, signal exit status.
#[cfg(unix)]
pub fn die_by_sigpipe() -> ! {
    die_by_signal(libc::SIGPIPE)
}

/// Ends the process by `signal` with its default action (the parent sees death
/// by that signal, not an exit status). A signal number that is not a valid
/// terminating one (0 when none arrived) falls back to `SIGTERM`.
#[cfg(unix)]
fn die_by_signal(signal: libc::c_int) -> ! {
    let signal = if signal > 0 { signal } else { libc::SIGTERM };
    // SAFETY: resets the signal's disposition to the default and raises it; no
    // handler code or shared memory is involved. The raising thread does not
    // block the signal, and a default-terminate signal ends the whole process.
    unsafe {
        libc::signal(signal, libc::SIG_DFL);
        libc::raise(signal);
    }
    // `raise` of a default-terminate signal does not return.
    std::process::abort()
}

/// A writer that ends the process by `SIGPIPE` when the reader is gone, like
/// Go's `os.Stdout`/`os.Stderr`; other errors pass through unchanged.
pub struct SigpipeWriter<W>(pub W);

impl<W: io::Write> io::Write for SigpipeWriter<W> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.0.write(buf).inspect_err(|error| {
            if error.kind() == io::ErrorKind::BrokenPipe {
                die_by_sigpipe();
            }
        })
    }

    fn flush(&mut self) -> io::Result<()> {
        self.0.flush().inspect_err(|error| {
            if error.kind() == io::ErrorKind::BrokenPipe {
                die_by_sigpipe();
            }
        })
    }
}

/// Go `os.Hostname()` (empty when unavailable, like Go's ignored error).
#[cfg(unix)]
pub fn hostname() -> String {
    let mut buffer = [0_u8; 256];
    // SAFETY: `buffer` is valid for `buffer.len()` bytes; the result is
    // NUL-terminated on success (the last byte is forced to NUL).
    let status = unsafe { libc::gethostname(buffer.as_mut_ptr().cast(), buffer.len() - 1) };
    if status != 0 {
        return String::new();
    }
    let end = buffer
        .iter()
        .position(|byte| *byte == 0)
        .unwrap_or(buffer.len());
    String::from_utf8_lossy(&buffer[..end]).into_owned()
}

/// Go's `bufio.Scanner` over stdin discarding every line: the returned flag
/// is set once stdin reaches EOF, fails, or a single line exceeds the
/// scanner's 64 KiB token limit.
pub fn watch_stdin_closed() -> std::sync::mpsc::Receiver<()> {
    const MAX_TOKEN: usize = 64 * 1024;
    let (sender, receiver) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let mut stdin = io::stdin().lock();
        let mut buffer = [0_u8; 8192];
        let mut line = 0_usize;
        loop {
            match stdin.read(&mut buffer) {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    for byte in &buffer[..n] {
                        if *byte == b'\n' {
                            line = 0;
                        } else {
                            line += 1;
                        }
                    }
                    if line >= MAX_TOKEN {
                        break;
                    }
                }
            }
        }
        let _ = sender.send(());
    });
    receiver
}
