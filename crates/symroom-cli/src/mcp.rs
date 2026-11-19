#![deny(unsafe_code)]

use std::{
    borrow::Cow,
    collections::{BTreeMap, VecDeque},
    ffi::{OsStr, OsString},
    fs,
    io::{self, BufRead, Write},
    panic::{self, AssertUnwindSafe},
    path::{Path, PathBuf},
    process::ExitCode,
    sync::{
        Arc, Condvar, Mutex, PoisonError,
        atomic::{AtomicBool, AtomicU64, Ordering},
        mpsc,
    },
    thread,
    time::{Duration, Instant},
};

use serde::Serialize;
use serde_json::{Value, json, value::RawValue};
use sha2::{Digest, Sha256};
use symroom_core::goio;

const INSTRUCTIONS: &str = "Use room_* tools to inspect and record the signed room work record. There is no approval-granting tool in this server.";
const MCP_USAGE: &str = "Usage of mcp:\n  -artifact-root string\n    \tArtifact root directory\n  -identity string\n    \tSigning identity name\n  -room string\n    \tRoom directory (default \".\")\n";
const MAX_FRAME_BYTES: usize = 1 << 20;
const MAX_HEADER_BYTES: usize = 64 << 10;
const MAX_HEADER_LINES: usize = 100;
/// Go `encoding/json` `maxNestingDepth`: a scanner error past this many open
/// containers.
const MAX_NESTING_DEPTH: usize = 10_000;
/// Upper bound on worker threads running `tools/call` requests. Go starts one
/// goroutine per call; an OS thread per call would exhaust the thread limit
/// (a panic-abort in release builds) under a flood of long-running
/// `room_run_wait` calls, so calls beyond this many wait in a queue (the
/// reader keeps answering everything else). The test build uses a small cap
/// to keep the regression test fast.
#[cfg(not(test))]
pub const MAX_IN_FLIGHT_CALLS: usize = 512;
#[cfg(test)]
pub const MAX_IN_FLIGHT_CALLS: usize = 8;
/// Go's `json.Unmarshal` error for a `tools/call` params object that is not an
/// object, with the anonymous struct type spelled exactly as `reflect` prints it.
const GO_CALL_PARAMS_TYPE: &str = "struct { Name string \"json:\\\"name\\\"\"; Arguments json.RawMessage \"json:\\\"arguments\\\"\"; Meta map[string]interface {} \"json:\\\"_meta,omitempty\\\"\" }";

// Mirrors Go `flag.ExitOnError` for the mcp FlagSet: -h/-help prints usage to
// stderr and exits 0; an unknown flag is reported before its value is read;
// the first positional argument ends flag parsing. The identity resolver is
// injected so this module stays independent of the CLI config layer.
pub fn run_cli(
    args: &[OsString],
    resolve_identity: impl FnOnce(&str) -> Result<symroom_core::identity::Identity, ExitCode>,
) -> ExitCode {
    use crate::goflag::Spec;
    let parsed = match crate::goflag::parse_or_exit(
        args,
        &[
            Spec::string("room"),
            Spec::string("identity"),
            Spec::string("artifact-root"),
        ],
        MCP_USAGE,
    ) {
        Ok(parsed) => parsed,
        Err(code) => return code,
    };
    let room = if parsed.is_set("room") {
        PathBuf::from(goio::text_os(parsed.text("room")))
    } else {
        PathBuf::from(".")
    };
    let mut artifact_root = PathBuf::from(goio::text_os(parsed.text("artifact-root")));
    let identity_name = parsed.text("identity").to_owned();
    if artifact_root.as_os_str().is_empty() {
        artifact_root.clone_from(&room);
    }
    // Go `resolveIdentity` always runs, so a missing identity fails before serving.
    let identity = match resolve_identity(&identity_name) {
        Ok(identity) => identity,
        Err(code) => return code,
    };
    restore_default_sigpipe();
    let stdin = io::stdin();
    match serve_io_with_identity(
        stdin.lock(),
        GoStdout::new(),
        &room,
        &artifact_root,
        Some(&identity),
    ) {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("{error}");
            ExitCode::FAILURE
        }
    }
}

/// Go's runtime kills a process that writes to a broken pipe on file
/// descriptor 1 or 2 with `SIGPIPE`; Rust ignores the signal at startup and
/// reports `EPIPE` instead. The MCP server restores the default action so a
/// closed client pipe ends it the same way (no stderr text, signal status).
#[cfg(unix)]
#[allow(unsafe_code)]
fn restore_default_sigpipe() {
    // SAFETY: `signal` with `SIG_DFL` only resets the disposition of SIGPIPE;
    // no handler code is installed and no memory is shared.
    unsafe {
        libc::signal(libc::SIGPIPE, libc::SIG_DFL);
    }
}

#[cfg(not(unix))]
fn restore_default_sigpipe() {}

/// Standard output as Go's `os.Stdout` sees it. Rust's `io::stdout()` hides
/// `EBADF` (a closed or read-only descriptor) as success and buffers lines;
/// Go reports `write /dev/stdout: bad file descriptor`, which cancels the
/// serve context. This writer talks to a duplicate of descriptor 1 directly
/// and words its errors like Go's `*fs.PathError`.
struct GoStdout {
    file: Option<fs::File>,
}

impl GoStdout {
    #[cfg(unix)]
    fn new() -> Self {
        use std::os::fd::AsFd;
        Self {
            file: io::stdout()
                .as_fd()
                .try_clone_to_owned()
                .ok()
                .map(fs::File::from),
        }
    }

    #[cfg(not(unix))]
    fn new() -> Self {
        Self { file: None }
    }

    fn path_error(error: &io::Error) -> io::Error {
        io::Error::new(
            error.kind(),
            format!("write /dev/stdout: {}", goio::os_message(error)),
        )
    }
}

impl Write for GoStdout {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        match &mut self.file {
            Some(file) => file.write(buf).map_err(|error| Self::path_error(&error)),
            // Without a duplicable descriptor 1 (closed) Go's write fails with
            // EBADF; elsewhere fall back to the standard handle.
            None if cfg!(unix) => Err(Self::path_error(&io::Error::from_raw_os_error(9))),
            None => io::stdout().write(buf),
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        match &mut self.file {
            Some(file) => file.flush(),
            None if cfg!(unix) => Ok(()),
            None => io::stdout().flush(),
        }
    }
}

pub(crate) fn tools() -> Value {
    json!([
        {"name":"room_status","description":"Return room metadata and journal statistics","inputSchema":{"type":"object","properties":{}}},
        {"name":"room_journal_tail","description":"Return the merged signed journal tail","inputSchema":{"type":"object","properties":{"limit":{"type":"integer"}}}},
        {"name":"room_note_post","description":"Post a signed note to the room journal","inputSchema":{"type":"object","required":["text"],"properties":{"text":{"type":"string"}}}},
        {"name":"room_artifact_list","description":"List linked room artifacts","inputSchema":{"type":"object","properties":{}}},
        {"name":"room_artifact_link","description":"Link and hash an artifact, recording a signed event","inputSchema":{"type":"object","required":["path"],"properties":{"path":{"type":"string"},"title":{"type":"string"}}}},
        {"name":"room_run_request","description":"Request a run with a signed journal event","inputSchema":{"type":"object","required":["title"],"properties":{"title":{"type":"string"},"plan_file":{"type":"string"},"adapter":{"type":"string"}}}},
        {"name":"room_run_wait","description":"Wait for a run approval decision","inputSchema":{"type":"object","required":["run_id"],"properties":{"run_id":{"type":"string"},"timeout_seconds":{"type":"number"}}}},
        {"name":"room_checkpoint_request","description":"Request a signed human checkpoint","inputSchema":{"type":"object","required":["run_id","question"],"properties":{"run_id":{"type":"string"},"question":{"type":"string"}}}}
    ])
}

// ---------------------------------------------------------------------------
// Go `encoding/json` compatibility: syntax errors, string escaping, field
// matching. The JSON-RPC layer is byte-compared against Go, including the
// text of `Parse error:` messages.
// ---------------------------------------------------------------------------

fn is_space(c: u8) -> bool {
    matches!(c, b' ' | b'\t' | b'\r' | b'\n')
}

/// Go `quoteChar` from `encoding/json/scanner.go`.
fn go_quote_char(c: u8) -> String {
    match c {
        b'\'' => "'\\''".to_owned(),
        b'"' => "'\"'".to_owned(),
        7 => "'\\a'".to_owned(),
        8 => "'\\b'".to_owned(),
        9 => "'\\t'".to_owned(),
        10 => "'\\n'".to_owned(),
        11 => "'\\v'".to_owned(),
        12 => "'\\f'".to_owned(),
        13 => "'\\r'".to_owned(),
        b'\\' => "'\\\\'".to_owned(),
        0x20..=0x7e => format!("'{}'", char::from(c)),
        0xa1..=0xff if c != 0xad => format!("'{}'", char::from(c)),
        0..=0x1f | 0x7f => format!("'\\x{c:02x}'"),
        _ => format!("'\\u{c:04x}'"),
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum ScanState {
    BeginValueOrEmpty,
    BeginValue,
    BeginStringOrEmpty,
    BeginString,
    EndValue,
    EndTop,
    InString,
    InStringEsc,
    InStringEscU,
    InStringEscU1,
    InStringEscU2,
    InStringEscU3,
    Neg,
    One,
    Zero,
    Dot,
    Dot0,
    Exp,
    ExpSign,
    Exp0,
    T,
    Tr,
    Tru,
    F,
    Fa,
    Fal,
    Fals,
    N,
    Nu,
    Nul,
    Error,
}

#[derive(Clone, Copy)]
enum ParseState {
    ObjectKey,
    ObjectValue,
    ArrayValue,
}

/// Port of Go's `encoding/json` validity scanner (`checkValid`), reproducing
/// its `SyntaxError` text byte for byte.
struct GoScanner {
    step: ScanState,
    end_top: bool,
    stack: Vec<ParseState>,
    error: Option<String>,
}

impl GoScanner {
    fn new() -> Self {
        Self {
            step: ScanState::BeginValue,
            end_top: false,
            stack: Vec::new(),
            error: None,
        }
    }

    fn fail(&mut self, c: u8, context: &str) -> bool {
        self.step = ScanState::Error;
        self.error = Some(format!("invalid character {} {context}", go_quote_char(c)));
        true
    }

    /// Go `pushParseState`: more than `maxNestingDepth` open containers is a
    /// syntax error at the opening byte.
    fn check_depth(&mut self, c: u8) -> bool {
        if self.stack.len() > MAX_NESTING_DEPTH {
            self.fail(c, "exceeded max depth")
        } else {
            false
        }
    }

    fn pop(&mut self) {
        self.stack.pop();
        if self.stack.is_empty() {
            self.step = ScanState::EndTop;
            self.end_top = true;
        } else {
            self.step = ScanState::EndValue;
        }
    }

    fn feed(&mut self, c: u8) -> bool {
        let state = self.step;
        self.run(state, c)
    }

    fn literal(&mut self, c: u8, expect: u8, next: ScanState, what: &str) -> bool {
        if c == expect {
            self.step = next;
            false
        } else {
            self.fail(
                c,
                &format!("in literal {what} (expecting '{}')", char::from(expect)),
            )
        }
    }

    #[expect(clippy::too_many_lines, reason = "direct port of the Go state machine")]
    fn run(&mut self, state: ScanState, c: u8) -> bool {
        use ScanState::{
            BeginString, BeginStringOrEmpty, BeginValue, BeginValueOrEmpty, Dot, Dot0, EndTop,
            EndValue, Error, Exp, Exp0, ExpSign, F, Fa, Fal, Fals, InString, InStringEsc,
            InStringEscU, InStringEscU1, InStringEscU2, InStringEscU3, N, Neg, Nu, Nul, One, T, Tr,
            Tru, Zero,
        };
        match state {
            BeginValueOrEmpty => {
                if is_space(c) {
                    return false;
                }
                if c == b']' {
                    return self.run(EndValue, c);
                }
                self.run(BeginValue, c)
            }
            BeginValue => {
                if is_space(c) {
                    return false;
                }
                match c {
                    b'{' => {
                        self.step = BeginStringOrEmpty;
                        self.stack.push(ParseState::ObjectKey);
                        self.check_depth(c)
                    }
                    b'[' => {
                        self.step = BeginValueOrEmpty;
                        self.stack.push(ParseState::ArrayValue);
                        self.check_depth(c)
                    }
                    b'"' => {
                        self.step = InString;
                        false
                    }
                    b'-' => {
                        self.step = Neg;
                        false
                    }
                    b'0' => {
                        self.step = Zero;
                        false
                    }
                    b't' => {
                        self.step = T;
                        false
                    }
                    b'f' => {
                        self.step = F;
                        false
                    }
                    b'n' => {
                        self.step = N;
                        false
                    }
                    b'1'..=b'9' => {
                        self.step = One;
                        false
                    }
                    _ => self.fail(c, "looking for beginning of value"),
                }
            }
            BeginStringOrEmpty => {
                if is_space(c) {
                    return false;
                }
                if c == b'}' {
                    if let Some(top) = self.stack.last_mut() {
                        *top = ParseState::ObjectValue;
                    }
                    return self.run(EndValue, c);
                }
                self.run(BeginString, c)
            }
            BeginString => {
                if is_space(c) {
                    return false;
                }
                if c == b'"' {
                    self.step = InString;
                    return false;
                }
                self.fail(c, "looking for beginning of object key string")
            }
            EndValue => {
                let Some(top) = self.stack.last().copied() else {
                    self.step = EndTop;
                    self.end_top = true;
                    return self.run(EndTop, c);
                };
                if is_space(c) {
                    self.step = EndValue;
                    return false;
                }
                match top {
                    ParseState::ObjectKey => {
                        if c == b':' {
                            if let Some(top) = self.stack.last_mut() {
                                *top = ParseState::ObjectValue;
                            }
                            self.step = BeginValue;
                            return false;
                        }
                        self.fail(c, "after object key")
                    }
                    ParseState::ObjectValue => {
                        if c == b',' {
                            if let Some(top) = self.stack.last_mut() {
                                *top = ParseState::ObjectKey;
                            }
                            self.step = BeginString;
                            return false;
                        }
                        if c == b'}' {
                            self.pop();
                            return false;
                        }
                        self.fail(c, "after object key:value pair")
                    }
                    ParseState::ArrayValue => {
                        if c == b',' {
                            self.step = BeginValue;
                            return false;
                        }
                        if c == b']' {
                            self.pop();
                            return false;
                        }
                        self.fail(c, "after array element")
                    }
                }
            }
            EndTop => {
                if !is_space(c) {
                    // Go records the error but reports scanEnd for this byte;
                    // the error surfaces on the next byte or at end of input.
                    self.fail(c, "after top-level value");
                }
                false
            }
            InString => {
                match c {
                    b'"' => self.step = EndValue,
                    b'\\' => self.step = InStringEsc,
                    0..=0x1f => return self.fail(c, "in string literal"),
                    _ => {}
                }
                false
            }
            InStringEsc => match c {
                b'b' | b'f' | b'n' | b'r' | b't' | b'\\' | b'/' | b'"' => {
                    self.step = InString;
                    false
                }
                b'u' => {
                    self.step = InStringEscU;
                    false
                }
                _ => self.fail(c, "in string escape code"),
            },
            InStringEscU | InStringEscU1 | InStringEscU2 | InStringEscU3 => {
                if c.is_ascii_hexdigit() {
                    self.step = match state {
                        InStringEscU => InStringEscU1,
                        InStringEscU1 => InStringEscU2,
                        InStringEscU2 => InStringEscU3,
                        _ => InString,
                    };
                    false
                } else {
                    self.fail(c, "in \\u hexadecimal character escape")
                }
            }
            Neg => match c {
                b'0' => {
                    self.step = Zero;
                    false
                }
                b'1'..=b'9' => {
                    self.step = One;
                    false
                }
                _ => self.fail(c, "in numeric literal"),
            },
            One => {
                if c.is_ascii_digit() {
                    self.step = One;
                    return false;
                }
                self.run(Zero, c)
            }
            Zero => match c {
                b'.' => {
                    self.step = Dot;
                    false
                }
                b'e' | b'E' => {
                    self.step = Exp;
                    false
                }
                _ => self.run(EndValue, c),
            },
            Dot => {
                if c.is_ascii_digit() {
                    self.step = Dot0;
                    return false;
                }
                self.fail(c, "after decimal point in numeric literal")
            }
            Dot0 => match c {
                b'0'..=b'9' => false,
                b'e' | b'E' => {
                    self.step = Exp;
                    false
                }
                _ => self.run(EndValue, c),
            },
            Exp => {
                if c == b'+' || c == b'-' {
                    self.step = ExpSign;
                    return false;
                }
                self.run(ExpSign, c)
            }
            ExpSign => {
                if c.is_ascii_digit() {
                    self.step = Exp0;
                    return false;
                }
                self.fail(c, "in exponent of numeric literal")
            }
            Exp0 => {
                if c.is_ascii_digit() {
                    return false;
                }
                self.run(EndValue, c)
            }
            T => self.literal(c, b'r', Tr, "true"),
            Tr => self.literal(c, b'u', Tru, "true"),
            Tru => self.literal(c, b'e', EndValue, "true"),
            F => self.literal(c, b'a', Fa, "false"),
            Fa => self.literal(c, b'l', Fal, "false"),
            Fal => self.literal(c, b's', Fals, "false"),
            Fals => self.literal(c, b'e', EndValue, "false"),
            N => self.literal(c, b'u', Nu, "null"),
            Nu => self.literal(c, b'l', Nul, "null"),
            Nul => self.literal(c, b'l', EndValue, "null"),
            Error => true,
        }
    }

    fn eof(&mut self) -> bool {
        if self.error.is_some() {
            return true;
        }
        if self.end_top {
            return false;
        }
        let state = self.step;
        self.run(state, b' ');
        if self.end_top {
            return false;
        }
        if self.error.is_none() {
            self.error = Some("unexpected end of JSON input".to_owned());
        }
        true
    }
}

/// Go `json.Valid` with the `SyntaxError` text of `json.Unmarshal`.
fn go_check_valid(data: &[u8]) -> Result<(), String> {
    let mut scanner = GoScanner::new();
    for &c in data {
        if scanner.feed(c) {
            return Err(scanner.error.unwrap_or_default());
        }
    }
    if scanner.eof() {
        return Err(scanner.error.unwrap_or_default());
    }
    Ok(())
}

/// Go `strconv.Quote` for the `%q` verb in `invalid Content-Length: %q`; a
/// byte that is not valid UTF-8 prints as `\xNN`.
fn go_quote(bytes: &[u8]) -> String {
    let mut out = String::from("\"");
    let mut rest = bytes;
    loop {
        let (text, invalid) = match std::str::from_utf8(rest) {
            Ok(text) => (text, None),
            Err(error) => {
                let (valid, after) = rest.split_at(error.valid_up_to());
                let width = error.error_len().unwrap_or(after.len());
                (
                    std::str::from_utf8(valid).unwrap_or_default(),
                    Some((width, after)),
                )
            }
        };
        for ch in text.chars() {
            match ch {
                '"' => out.push_str("\\\""),
                '\\' => out.push_str("\\\\"),
                '\n' => out.push_str("\\n"),
                '\r' => out.push_str("\\r"),
                '\t' => out.push_str("\\t"),
                '\u{7}' => out.push_str("\\a"),
                '\u{8}' => out.push_str("\\b"),
                '\u{b}' => out.push_str("\\v"),
                '\u{c}' => out.push_str("\\f"),
                c if (c as u32) < 0x20 || c as u32 == 0x7f => {
                    out.push_str(&format!("\\x{:02x}", c as u32));
                }
                c => out.push(c),
            }
        }
        let Some((width, after)) = invalid else {
            break;
        };
        for byte in &after[..width] {
            out.push_str(&format!("\\x{byte:02x}"));
        }
        rest = &after[width..];
    }
    out.push('"');
    out
}

/// Go `encoding/json` string encoding (HTML-safe, U+2028/U+2029 escaped).
fn go_write_string(out: &mut String, text: &str) {
    out.push('"');
    for ch in text.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            '\u{8}' => out.push_str("\\b"),
            '\u{c}' => out.push_str("\\f"),
            '<' | '>' | '&' | '\u{2028}' | '\u{2029}' => {
                out.push_str(&format!("\\u{:04x}", ch as u32));
            }
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
}

/// Go `json.Marshal` of a generic value: object keys sorted, HTML-safe strings.
fn go_marshal(value: &Value, out: &mut String) {
    match value {
        Value::Null => out.push_str("null"),
        Value::Bool(flag) => out.push_str(if *flag { "true" } else { "false" }),
        Value::Number(number) => out.push_str(&number.to_string()),
        Value::String(text) => go_write_string(out, text),
        Value::Array(items) => {
            out.push('[');
            for (index, item) in items.iter().enumerate() {
                if index > 0 {
                    out.push(',');
                }
                go_marshal(item, out);
            }
            out.push(']');
        }
        Value::Object(map) => {
            let sorted: BTreeMap<&String, &Value> = map.iter().collect();
            out.push('{');
            for (index, (key, item)) in sorted.into_iter().enumerate() {
                if index > 0 {
                    out.push(',');
                }
                go_write_string(out, key);
                out.push(':');
                go_marshal(item, out);
            }
            out.push('}');
        }
    }
}

fn go_marshal_string(value: &Value) -> String {
    let mut out = String::new();
    go_marshal(value, &mut out);
    out
}

/// Re-escape serde output the way `json.Marshal` does (HTML-safe).
fn go_html_escape(rendered: &str) -> String {
    rendered
        .replace('&', "\\u0026")
        .replace('<', "\\u003c")
        .replace('>', "\\u003e")
        .replace('\u{2028}', "\\u2028")
        .replace('\u{2029}', "\\u2029")
}

/// Go's decoder turns every invalid UTF-8 byte inside a JSON string into one
/// U+FFFD (it decodes rune by rune), unlike `String::from_utf8_lossy`, which
/// collapses a truncated sequence into a single replacement character.
fn go_lossy_utf8(bytes: &[u8]) -> Cow<'_, str> {
    if let Ok(text) = std::str::from_utf8(bytes) {
        return Cow::Borrowed(text);
    }
    let mut out = String::with_capacity(bytes.len() + 8);
    let mut rest = bytes;
    loop {
        match std::str::from_utf8(rest) {
            Ok(text) => {
                out.push_str(text);
                return Cow::Owned(out);
            }
            Err(error) => {
                let (valid, after) = rest.split_at(error.valid_up_to());
                out.push_str(std::str::from_utf8(valid).unwrap_or_default());
                let invalid = error.error_len().unwrap_or(after.len());
                for _ in 0..invalid {
                    out.push('\u{fffd}');
                }
                rest = &after[invalid..];
            }
        }
    }
}

fn hex4(bytes: &[u8]) -> Option<u16> {
    u16::from_str_radix(std::str::from_utf8(bytes.get(..4)?).ok()?, 16).ok()
}

/// Go `unquote` replaces an unpaired `\uD800`-`\uDFFF` escape with U+FFFD and
/// consumes only that escape; serde_json rejects the same input. Rewrite such
/// escapes to `\uFFFD` in already-validated JSON text before handing it to
/// serde_json.
fn go_sanitize_surrogates(text: &str) -> Cow<'_, str> {
    let bytes = text.as_bytes();
    let mut out: Option<String> = None;
    let mut copied = 0;
    let mut index = 0;
    let mut in_string = false;
    while index < bytes.len() {
        let byte = bytes[index];
        if !in_string {
            in_string = byte == b'"';
            index += 1;
            continue;
        }
        match byte {
            b'"' => {
                in_string = false;
                index += 1;
            }
            b'\\' if bytes.get(index + 1) == Some(&b'u') => {
                let code = hex4(&bytes[index + 2..]);
                let paired = matches!(code, Some(0xd800..=0xdbff))
                    && bytes.get(index + 6) == Some(&b'\\')
                    && bytes.get(index + 7) == Some(&b'u')
                    && matches!(hex4(&bytes[index + 8..]), Some(0xdc00..=0xdfff));
                if paired {
                    index += 12;
                } else {
                    if matches!(code, Some(0xd800..=0xdfff)) {
                        let buffer = out.get_or_insert_with(String::new);
                        buffer.push_str(&text[copied..index]);
                        buffer.push_str("\\ufffd");
                        copied = index + 6;
                    }
                    index += 6;
                }
            }
            b'\\' => index += 2,
            _ => index += 1,
        }
    }
    match out {
        Some(mut buffer) => {
            buffer.push_str(&text[copied..]);
            Cow::Owned(buffer)
        }
        None => Cow::Borrowed(text),
    }
}

/// The JSON kind of a raw, already validated value, named as Go's
/// `UnmarshalTypeError` names it. Looks only at the first byte, so nesting
/// depth never matters.
fn raw_kind(raw: &str) -> &'static str {
    match raw.trim_start().as_bytes().first() {
        Some(b'{') => "object",
        Some(b'[') => "array",
        Some(b'"') => "string",
        Some(b't' | b'f') => "bool",
        Some(b'n') => "null",
        _ => "number",
    }
}

fn skip_space(bytes: &[u8], mut index: usize) -> usize {
    while bytes.get(index).is_some_and(|byte| is_space(*byte)) {
        index += 1;
    }
    index
}

/// Index just past the string literal that starts at `start`.
fn string_end(bytes: &[u8], start: usize) -> Option<usize> {
    let mut index = start + 1;
    while let Some(byte) = bytes.get(index) {
        match byte {
            b'"' => return Some(index + 1),
            b'\\' => index += 2,
            _ => index += 1,
        }
    }
    None
}

/// Index just past the JSON value that starts at `start`.
fn value_end(bytes: &[u8], start: usize) -> Option<usize> {
    match bytes.get(start)? {
        b'"' => string_end(bytes, start),
        b'{' | b'[' => {
            let mut depth = 0_usize;
            let mut index = start;
            while let Some(byte) = bytes.get(index) {
                match byte {
                    b'"' => index = string_end(bytes, index)?,
                    b'{' | b'[' => {
                        depth += 1;
                        index += 1;
                    }
                    b'}' | b']' => {
                        depth -= 1;
                        index += 1;
                        if depth == 0 {
                            return Some(index);
                        }
                    }
                    _ => index += 1,
                }
            }
            None
        }
        _ => {
            let mut index = start;
            while bytes
                .get(index)
                .is_some_and(|byte| !is_space(*byte) && !matches!(byte, b',' | b'}' | b']'))
            {
                index += 1;
            }
            Some(index)
        }
    }
}

/// Ordered members of a JSON object (duplicates kept) with each value as raw
/// text, so Go's case-insensitive "last match wins" decoding can be replayed.
/// It is a byte scanner over text that already passed `go_check_valid`, so
/// unlike serde_json it has no recursion limit: Go accepts nesting up to
/// `MAX_NESTING_DEPTH`.
fn split_members(text: &str) -> Option<Vec<(String, &str)>> {
    let bytes = text.as_bytes();
    let mut index = skip_space(bytes, 0);
    if bytes.get(index) != Some(&b'{') {
        return None;
    }
    index += 1;
    let mut members = Vec::new();
    loop {
        index = skip_space(bytes, index);
        match bytes.get(index)? {
            b'}' => return Some(members),
            b',' => {
                index += 1;
                continue;
            }
            b'"' => {}
            _ => return None,
        }
        let key_end = string_end(bytes, index)?;
        let key: String = serde_json::from_str(&text[index..key_end]).ok()?;
        index = skip_space(bytes, key_end);
        if bytes.get(index) != Some(&b':') {
            return None;
        }
        index = skip_space(bytes, index + 1);
        let end = value_end(bytes, index)?;
        members.push((key, &text[index..end]));
        index = end;
    }
}

/// Decoded JSON object with Go struct-decoding semantics: fields match
/// case-insensitively, the last duplicate wins, JSON `null` leaves a field
/// unchanged and any type mismatch marks the whole decode as failed while the
/// remaining fields still decode.
struct GoObject {
    failed: bool,
    members: Vec<(String, Value)>,
}

impl GoObject {
    /// `json.Unmarshal(raw, &struct)` where `raw` may be absent (nil).
    fn decode(raw: Option<&str>) -> Self {
        let mut object = Self {
            failed: false,
            members: Vec::new(),
        };
        let Some(raw) = raw else {
            object.failed = true;
            return object;
        };
        match raw_kind(raw) {
            "null" => {}
            "object" => match split_members(raw) {
                Some(members) => {
                    object.members = members
                        .into_iter()
                        .map(|(key, raw)| {
                            // A literal serde cannot represent (an overflowing
                            // exponent, or nesting beyond serde's recursion
                            // limit) is a Go decode error for any typed field;
                            // a non-string sentinel models it.
                            let value = serde_json::from_str(raw).unwrap_or(Value::Bool(false));
                            (key, value)
                        })
                        .collect();
                }
                None => object.failed = true,
            },
            _ => object.failed = true,
        }
        object
    }

    fn string(&mut self, name: &str) -> String {
        let mut out = String::new();
        for (key, value) in &self.members {
            if key.eq_ignore_ascii_case(name) {
                match value {
                    Value::String(text) => out.clone_from(text),
                    Value::Null => {}
                    _ => self.failed = true,
                }
            }
        }
        out
    }

    fn int(&mut self, name: &str) -> i64 {
        let mut out = 0;
        for (key, value) in &self.members {
            if key.eq_ignore_ascii_case(name) {
                match value {
                    Value::Number(number) => {
                        if let Some(n) = number.as_i64() {
                            out = n;
                        } else {
                            self.failed = true;
                        }
                    }
                    Value::Null => {}
                    _ => self.failed = true,
                }
            }
        }
        out
    }

    fn float(&mut self, name: &str) -> f64 {
        let mut out = 0.0;
        for (key, value) in &self.members {
            if key.eq_ignore_ascii_case(name) {
                match value {
                    // Go reports a literal beyond float64's range (for example
                    // `1e400`) as a decode error instead of storing infinity.
                    Value::Number(number) => match number.as_f64() {
                        Some(value) => out = value,
                        None => self.failed = true,
                    },
                    Value::Null => {}
                    _ => self.failed = true,
                }
            }
        }
        out
    }
}

// ---------------------------------------------------------------------------
// Framing and JSON-RPC envelope (Go `corekit/mcpserver`).
// ---------------------------------------------------------------------------

#[derive(Clone, Copy, PartialEq, Eq)]
enum Mode {
    Framed,
    Line,
}

struct Request {
    has_id: bool,
    /// JSON text echoed in the response `id` member (`null` when absent).
    id: String,
    method: String,
    params: Option<String>,
}

enum ReadError {
    Parse(String, Mode),
    InvalidRequest(Mode),
    Fatal(io::Error),
}

fn fatal(kind: io::ErrorKind, message: impl Into<String>) -> ReadError {
    ReadError::Fatal(io::Error::new(kind, message.into()))
}

/// Go `readLineLimited`: one `\n`-terminated line (kept), `eof` set when the
/// stream ended first.
fn read_line_limited<R: BufRead>(input: &mut R) -> io::Result<(Vec<u8>, bool)> {
    let mut line = Vec::new();
    loop {
        let buffer = input.fill_buf()?;
        if buffer.is_empty() {
            return Ok((line, true));
        }
        let (take, found) = buffer
            .iter()
            .position(|byte| *byte == b'\n')
            .map_or((buffer.len(), false), |index| (index + 1, true));
        if line.len() + take > MAX_FRAME_BYTES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("line exceeds {MAX_FRAME_BYTES} bytes"),
            ));
        }
        line.extend_from_slice(&buffer[..take]);
        input.consume(take);
        if found {
            return Ok((line, false));
        }
    }
}

/// The first character of `bytes` when it starts with a complete, valid UTF-8
/// sequence (Go's `utf8.DecodeRune` reports an invalid byte as RuneError,
/// which is not a space).
fn first_char(bytes: &[u8]) -> Option<(char, usize)> {
    (1..=bytes.len().min(4)).find_map(|width| {
        std::str::from_utf8(&bytes[..width])
            .ok()
            .and_then(|text| text.chars().next())
            .map(|ch| (ch, width))
    })
}

fn last_char(bytes: &[u8]) -> Option<(char, usize)> {
    (1..=bytes.len().min(4)).find_map(|width| {
        std::str::from_utf8(&bytes[bytes.len() - width..])
            .ok()
            .and_then(|text| text.chars().next_back())
            .filter(|ch| ch.len_utf8() == width)
            .map(|ch| (ch, width))
    })
}

/// Go `strings.TrimSpace` over bytes that may not be valid UTF-8, so a line is
/// trimmed without first replacing its invalid bytes.
fn go_trim_space_bytes(mut bytes: &[u8]) -> &[u8] {
    while let Some((ch, width)) = first_char(bytes) {
        if !ch.is_whitespace() {
            break;
        }
        bytes = &bytes[width..];
    }
    while let Some((ch, width)) = last_char(bytes) {
        if !ch.is_whitespace() {
            break;
        }
        bytes = &bytes[..bytes.len() - width];
    }
    bytes
}

/// Go `looksLikeJSONLine`. `json.Valid` implies the first-byte test below, so
/// the first byte alone decides.
fn looks_like_json_line(line: &[u8]) -> bool {
    match line.first() {
        None => false,
        Some(b'{' | b'[' | b'"' | b'-' | b't' | b'f' | b'n') => true,
        Some(byte) => byte.is_ascii_digit(),
    }
}

fn content_length_value(rest: &[u8]) -> Result<i64, ReadError> {
    let value = go_trim_space_bytes(rest);
    std::str::from_utf8(value)
        .ok()
        .and_then(|text| text.parse::<i64>().ok())
        .ok_or_else(|| {
            fatal(
                io::ErrorKind::InvalidData,
                format!("invalid Content-Length: {}", go_quote(value)),
            )
        })
}

/// Go `readRequest`: a line of JSON or a `Content-Length` frame. `Ok(None)` is
/// a clean end of stream.
fn read_request<R: BufRead>(input: &mut R) -> Result<Option<(Request, Mode)>, ReadError> {
    let mut total_bytes = 0;
    let line = loop {
        let (raw, eof) = read_line_limited(input).map_err(ReadError::Fatal)?;
        total_bytes += raw.len();
        let trimmed = go_trim_space_bytes(&raw);
        if eof {
            if raw.is_empty() {
                return Ok(None);
            }
            break trimmed.to_vec();
        }
        if !trimmed.is_empty() {
            break trimmed.to_vec();
        }
    };

    if looks_like_json_line(&line) {
        return parse_json_request(&line, Mode::Line).map(Some);
    }

    let mut header_bytes = total_bytes;
    let mut header_lines = 1;
    if header_bytes > MAX_HEADER_BYTES || header_lines > MAX_HEADER_LINES {
        return Err(fatal(
            io::ErrorKind::InvalidData,
            "framed header limits exceeded",
        ));
    }
    let mut content_length = None;
    if let Some(rest) = line.strip_prefix(b"Content-Length:") {
        content_length = Some(content_length_value(rest)?);
    }
    loop {
        let (raw, eof) = read_line_limited(input).map_err(ReadError::Fatal)?;
        if eof {
            return Ok(None);
        }
        let mut trimmed = raw.as_slice();
        while let Some(stripped) = trimmed
            .strip_suffix(b"\n")
            .or_else(|| trimmed.strip_suffix(b"\r"))
        {
            trimmed = stripped;
        }
        if trimmed.is_empty() {
            break;
        }
        header_bytes += raw.len();
        header_lines += 1;
        if header_bytes > MAX_HEADER_BYTES || header_lines > MAX_HEADER_LINES {
            return Err(fatal(
                io::ErrorKind::InvalidData,
                "framed header limits exceeded",
            ));
        }
        if let Some(rest) = trimmed.strip_prefix(b"Content-Length:") {
            content_length = Some(content_length_value(rest)?);
        }
    }
    let Some(length) = content_length else {
        return Err(fatal(
            io::ErrorKind::InvalidData,
            "missing Content-Length header",
        ));
    };
    if length <= 0 || length > MAX_FRAME_BYTES as i64 {
        return Err(fatal(
            io::ErrorKind::InvalidData,
            format!("invalid Content-Length: {length}"),
        ));
    }
    let mut body = vec![0; length as usize];
    let mut filled = 0;
    while filled < body.len() {
        match input.read(&mut body[filled..]) {
            Ok(0) => {
                let reason = if filled == 0 { "EOF" } else { "unexpected EOF" };
                return Err(fatal(
                    io::ErrorKind::UnexpectedEof,
                    format!("read body: {reason}"),
                ));
            }
            Ok(read) => filled += read,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(error) => return Err(fatal(error.kind(), format!("read body: {error}"))),
        }
    }
    parse_json_request(&body, Mode::Framed).map(Some)
}

fn valid_params(text: &str) -> bool {
    matches!(text.trim_start().as_bytes().first(), Some(b'{' | b'['))
}

/// Go `parseJSONRequest`: syntax errors are parse errors; every shape error is
/// an invalid request.
fn parse_json_request(data: &[u8], mode: Mode) -> Result<(Request, Mode), ReadError> {
    if let Err(message) = go_check_valid(data) {
        return Err(ReadError::Parse(message, mode));
    }
    // The scanner has accepted the bytes, so what remains is Go's decode:
    // invalid UTF-8 and unpaired surrogate escapes inside strings become
    // U+FFFD instead of failing.
    let text = go_lossy_utf8(data);
    let text = go_sanitize_surrogates(&text);
    let Some(members) = split_members(&text) else {
        return Err(ReadError::InvalidRequest(mode));
    };
    let mut jsonrpc = String::new();
    let mut method = String::new();
    let mut id_raw: Option<&str> = None;
    let mut params: Option<&str> = None;
    let mut type_error = false;
    let mut has_id = false;
    let mut has_params = false;
    for (key, raw) in &members {
        has_id |= key == "id";
        has_params |= key == "params";
        let lower = key.to_ascii_lowercase();
        match lower.as_str() {
            "jsonrpc" | "method" => match raw_kind(raw) {
                "string" => {
                    let value: String = serde_json::from_str(raw).unwrap_or_default();
                    if lower == "jsonrpc" {
                        jsonrpc = value;
                    } else {
                        method = value;
                    }
                }
                "null" => {}
                _ => type_error = true,
            },
            "id" => id_raw = Some(*raw),
            "params" => params = Some(*raw),
            _ => {}
        }
    }
    let id_text = id_raw.unwrap_or("null").to_owned();
    let id_valid = matches!(raw_kind(&id_text), "null" | "string" | "number");
    if type_error
        || jsonrpc != "2.0"
        || method.is_empty()
        || (has_id && !id_valid)
        || (has_params && !params.is_some_and(valid_params))
    {
        return Err(ReadError::InvalidRequest(mode));
    }
    let id = match serde_json::from_str::<Value>(&id_text) {
        Ok(Value::String(value)) => go_marshal_string(&Value::String(value)),
        _ => id_text,
    };
    Ok((
        Request {
            has_id,
            id,
            method,
            params: params.map(str::to_owned),
        },
        mode,
    ))
}

fn render_result(id: &str, result: &Value) -> String {
    format!(
        "{{\"jsonrpc\":\"2.0\",\"id\":{id},\"result\":{}}}",
        go_marshal_string(result)
    )
}

fn render_error(id: &str, code: i64, message: &str) -> String {
    let error = go_marshal_string(&json!({"code": code, "message": message}));
    format!("{{\"jsonrpc\":\"2.0\",\"id\":{id},\"error\":{error}}}")
}

fn write_frame<W: Write>(output: &mut W, mode: Mode, body: &str) -> io::Result<()> {
    let mut frame = Vec::with_capacity(body.len() + 32);
    if mode == Mode::Line {
        frame.extend_from_slice(body.as_bytes());
        frame.push(b'\n');
    } else {
        frame.extend_from_slice(format!("Content-Length: {}\r\n\r\n", body.len()).as_bytes());
        frame.extend_from_slice(body.as_bytes());
    }
    output.write_all(&frame)?;
    output.flush()
}

type SharedOutput<W> = Arc<Mutex<W>>;

fn write_shared<W: Write>(output: &SharedOutput<W>, mode: Mode, body: &str) -> io::Result<()> {
    let mut output = output
        .lock()
        .map_err(|_| io::Error::other("MCP output lock poisoned"))?;
    // Go `recordWriteErr` wraps the first failed response write.
    write_frame(&mut *output, mode, body).map_err(|error| {
        io::Error::new(error.kind(), format!("mcpserver: write response: {error}"))
    })
}

pub fn serve_io_with_identity<R: BufRead, W: Write + Send>(
    input: R,
    output: W,
    room_dir: &Path,
    artifact_root: &Path,
    identity: Option<&symroom_core::identity::Identity>,
) -> io::Result<()> {
    serve_io_with_search_path(input, output, room_dir, artifact_root, identity, None)
}

/// One accepted `tools/call` with the instant it was read; Go starts the
/// handler's `room_run_wait` deadline when the goroutine starts, i.e. at
/// receipt, so a queued call keeps its original clock.
struct Job {
    request: Request,
    mode: Mode,
    received: Instant,
}

struct SchedulerState {
    running: usize,
    pending: VecDeque<Job>,
}

/// Runs `tools/call` requests on at most `MAX_IN_FLIGHT_CALLS` threads. Go
/// starts one goroutine per call; the reader here never blocks on the cap
/// (so `ping`, `tools/list` and parse errors are still answered at once) and
/// calls beyond the cap wait in an in-memory queue until a worker frees up.
struct Scheduler {
    state: Mutex<SchedulerState>,
    idle: Condvar,
}

impl Scheduler {
    fn new() -> Self {
        Self {
            state: Mutex::new(SchedulerState {
                running: 0,
                pending: VecDeque::new(),
            }),
            idle: Condvar::new(),
        }
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, SchedulerState> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Takes a worker slot, or queues `job` when every slot is busy.
    fn admit(&self, job: Job) -> Option<Job> {
        let mut state = self.lock();
        if state.running >= MAX_IN_FLIGHT_CALLS {
            state.pending.push_back(job);
            return None;
        }
        state.running += 1;
        Some(job)
    }

    /// Called by a worker after a job: the next queued job, or releases the
    /// slot.
    fn next_or_release(&self) -> Option<Job> {
        let mut state = self.lock();
        if let Some(job) = state.pending.pop_front() {
            return Some(job);
        }
        state.running -= 1;
        self.idle.notify_all();
        None
    }

    /// A worker could not be started: releases its slot and, when no worker
    /// is left to drain the queue, hands the queued jobs back.
    fn spawn_failed(&self) -> Vec<Job> {
        let mut state = self.lock();
        state.running -= 1;
        let orphans = if state.running == 0 {
            state.pending.drain(..).collect()
        } else {
            Vec::new()
        };
        self.idle.notify_all();
        orphans
    }

    /// Blocks until no call is running or queued (Go `wg.Wait()`).
    fn wait_idle(&self) {
        let mut state = self.lock();
        while state.running > 0 || !state.pending.is_empty() {
            state = self
                .idle
                .wait(state)
                .unwrap_or_else(PoisonError::into_inner);
        }
    }
}

/// `serve_io_with_identity` with an explicit executable search path for the
/// `symdesk` lookup of `room_artifact_link` (`None` uses the process `PATH`).
/// Tests use it to make that lookup deterministic without touching the process
/// environment.
pub fn serve_io_with_search_path<R: BufRead, W: Write + Send>(
    mut input: R,
    output: W,
    room_dir: &Path,
    artifact_root: &Path,
    identity: Option<&symroom_core::identity::Identity>,
    search_path: Option<&OsStr>,
) -> io::Result<()> {
    let output: SharedOutput<W> = Arc::new(Mutex::new(output));
    let cancelled = Arc::new(AtomicBool::new(false));
    let scheduler = Scheduler::new();
    let (errors, worker_errors) = mpsc::channel::<io::Error>();

    // Runs one call and writes its response. A failed write cancels the serve
    // context like Go's `recordWriteErr`, so waiting tools stop at once.
    let run_job = |job: Job, errors: &mpsc::Sender<io::Error>| {
        let response = guarded_call(
            &job.request,
            room_dir,
            artifact_root,
            identity,
            search_path,
            &cancelled,
            job.received,
        );
        if job.request.has_id
            && let Err(error) = write_shared(&output, job.mode, &response)
        {
            cancelled.store(true, Ordering::SeqCst);
            let _ = errors.send(error);
        }
    };

    thread::scope(|scope| {
        let outcome = (|| -> io::Result<()> {
            loop {
                if let Ok(error) = worker_errors.try_recv() {
                    return Err(error);
                }
                match read_request(&mut input) {
                    Ok(None) => return Ok(()),
                    Err(ReadError::Parse(message, mode)) => {
                        scheduler.wait_idle();
                        let body = render_error("null", -32700, &format!("Parse error: {message}"));
                        write_shared(&output, mode, &body)?;
                    }
                    Err(ReadError::InvalidRequest(mode)) => {
                        scheduler.wait_idle();
                        let body = render_error("null", -32600, "Invalid Request");
                        write_shared(&output, mode, &body)?;
                    }
                    Err(ReadError::Fatal(error)) => {
                        return Err(io::Error::new(
                            error.kind(),
                            format!("mcpserver: read error: {error}"),
                        ));
                    }
                    Ok(Some((request, mode))) => {
                        if request.method == "tools/call" {
                            let (id, has_id) = (request.id.clone(), request.has_id);
                            let job = Job {
                                request,
                                mode,
                                received: Instant::now(),
                            };
                            let Some(job) = scheduler.admit(job) else {
                                continue;
                            };
                            let errors = errors.clone();
                            let (scheduler, run_job) = (&scheduler, &run_job);
                            let spawned = thread::Builder::new().spawn_scoped(scope, move || {
                                let mut job = job;
                                loop {
                                    run_job(job, &errors);
                                    match scheduler.next_or_release() {
                                        Some(next) => job = next,
                                        None => return,
                                    }
                                }
                            });
                            if let Err(error) = spawned {
                                // The OS refused another thread: answer the
                                // calls nobody can run with an internal error
                                // instead of aborting.
                                let mut refused: Vec<(String, Mode)> = scheduler
                                    .spawn_failed()
                                    .into_iter()
                                    .filter(|job| job.request.has_id)
                                    .map(|job| (job.request.id, job.mode))
                                    .collect();
                                if has_id {
                                    refused.push((id, mode));
                                }
                                for (id, mode) in refused {
                                    let body = render_error(
                                        &id,
                                        -32603,
                                        &format!("Internal error: cannot start handler: {error}"),
                                    );
                                    write_shared(&output, mode, &body)?;
                                }
                            }
                        } else {
                            let response = handle_sync(&request);
                            if request.has_id {
                                write_shared(&output, mode, &response)?;
                            }
                        }
                    }
                }
            }
        })();
        // Go cancels the serve context on an aborted stream so waiting tools
        // return `context canceled`; a clean EOF lets in-flight tools finish.
        if outcome.is_err() {
            cancelled.store(true, Ordering::SeqCst);
        }
        scheduler.wait_idle();
        drop(errors);
        match outcome {
            Ok(()) => worker_errors.try_recv().map_or(Ok(()), Err),
            Err(error) => Err(error),
        }
    })
}

fn handle_sync(request: &Request) -> String {
    let id = request.id.as_str();
    match request.method.as_str() {
        "initialize" => render_result(
            id,
            &json!({
                "protocolVersion": "2024-11-05",
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "symroom", "version": "0.1.0"},
                "instructions": INSTRUCTIONS,
            }),
        ),
        "ping" => render_result(id, &json!({})),
        "tools/list" => render_result(id, &json!({"tools": tools()})),
        method => render_error(id, -32601, &format!("Method not found: {method}")),
    }
}

/// Go `handleRequest` recovers handler panics into `-32603`.
fn guarded_call(
    request: &Request,
    room_dir: &Path,
    artifact_root: &Path,
    identity: Option<&symroom_core::identity::Identity>,
    search_path: Option<&OsStr>,
    cancelled: &AtomicBool,
    received: Instant,
) -> String {
    let outcome = panic::catch_unwind(AssertUnwindSafe(|| {
        call(
            request,
            room_dir,
            artifact_root,
            identity,
            search_path,
            cancelled,
            received,
        )
    }));
    outcome
        .unwrap_or_else(|_| render_error(&request.id, -32603, "Internal error: handler panicked"))
}

/// A failing tool handler: either a tool error result or a Go-style panic.
pub(crate) enum Failure {
    Tool(String),
    Panic,
}

impl From<String> for Failure {
    fn from(message: String) -> Self {
        Self::Tool(message)
    }
}

impl From<&str> for Failure {
    fn from(message: &str) -> Self {
        Self::Tool(message.to_owned())
    }
}

fn tool_result(id: &str, text: String) -> String {
    render_result(
        id,
        &json!({"content":[{"type":"text","text":text}],"isError":false}),
    )
}

fn tool_error(id: &str, text: String) -> String {
    render_result(
        id,
        &json!({"content":[{"type":"text","text":text}],"isError":true}),
    )
}

/// Go `handleToolsCall` parameter decoding. Returns the tool name and the raw
/// `arguments` member.
fn decode_call_params(params: Option<&str>) -> Result<(String, Option<String>), String> {
    let Some(params) = params else {
        return Err("unexpected end of JSON input".to_owned());
    };
    match raw_kind(params) {
        "null" => return Ok((String::new(), None)),
        "object" => {}
        other => {
            return Err(format!(
                "json: cannot unmarshal {other} into Go value of type {GO_CALL_PARAMS_TYPE}"
            ));
        }
    }
    let Some(members) = split_members(params) else {
        return Err("unexpected end of JSON input".to_owned());
    };
    let mut name = String::new();
    let mut arguments = None;
    let mut first_error: Option<String> = None;
    for (key, raw) in &members {
        let kind = raw_kind(raw);
        if key.eq_ignore_ascii_case("name") {
            match kind {
                "string" => name = serde_json::from_str(raw).unwrap_or_default(),
                "null" => {}
                other => {
                    first_error.get_or_insert_with(|| {
                        format!(
                            "json: cannot unmarshal {other} into Go struct field .name of type string"
                        )
                    });
                }
            }
        } else if key.eq_ignore_ascii_case("arguments") {
            arguments = Some((*raw).to_owned());
        } else if key.eq_ignore_ascii_case("_meta") {
            match kind {
                "object" | "null" => {}
                other => {
                    first_error.get_or_insert_with(|| {
                        format!(
                            "json: cannot unmarshal {other} into Go struct field ._meta of type map[string]interface {{}}"
                        )
                    });
                }
            }
        }
    }
    first_error.map_or(Ok((name, arguments)), Err)
}

fn call(
    request: &Request,
    room_dir: &Path,
    artifact_root: &Path,
    identity: Option<&symroom_core::identity::Identity>,
    search_path: Option<&OsStr>,
    cancelled: &AtomicBool,
    received: Instant,
) -> String {
    let id = request.id.as_str();
    let (name, arguments) = match decode_call_params(request.params.as_deref()) {
        Ok(decoded) => decoded,
        Err(message) => {
            return render_error(id, -32602, &format!("Invalid params: {message}"));
        }
    };
    if !is_room_tool(&name) {
        return render_error(id, -32601, &format!("Unknown tool: {name}"));
    }
    let outcome = run_tool(
        &name,
        arguments.as_deref(),
        room_dir,
        artifact_root,
        identity,
        search_path,
        cancelled,
        received,
    );
    match outcome {
        Ok(text) => tool_result(id, text),
        Err(Failure::Tool(message)) => tool_error(id, message),
        Err(Failure::Panic) => render_error(id, -32603, "Internal error: handler panicked"),
    }
}

pub(crate) fn is_room_tool(name: &str) -> bool {
    tools()
        .as_array()
        .is_some_and(|items| items.iter().any(|item| item["name"] == name))
}

/// The tools that append a signed event; every other tool only reads.
#[cfg_attr(
    test,
    allow(dead_code, reason = "used by the embedding in the library build")
)]
pub(crate) fn is_mutating(name: &str) -> bool {
    matches!(
        name,
        "room_note_post" | "room_artifact_link" | "room_run_request" | "room_checkpoint_request"
    )
}

/// One known tool's handler (`name` is a catalog name, checked by the caller).
#[expect(
    clippy::too_many_arguments,
    reason = "the handlers need every piece of the serve context"
)]
pub(crate) fn run_tool(
    name: &str,
    arguments: Option<&str>,
    room_dir: &Path,
    artifact_root: &Path,
    identity: Option<&symroom_core::identity::Identity>,
    search_path: Option<&OsStr>,
    cancelled: &AtomicBool,
    received: Instant,
) -> Result<String, Failure> {
    let mut args = GoObject::decode(arguments);
    match name {
        "room_status" => room_status(room_dir).map_err(Failure::Tool),
        "room_journal_tail" => journal_tail(room_dir, &mut args),
        "room_artifact_list" => artifact_list(room_dir, artifact_root).map_err(Failure::Tool),
        "room_run_wait" => run_wait(room_dir, &mut args, cancelled, received),
        "room_note_post" => mutate_note(room_dir, &mut args, identity),
        "room_artifact_link" => {
            mutate_artifact(room_dir, artifact_root, &mut args, identity, search_path)
        }
        "room_run_request" => mutate_run(room_dir, &mut args, identity),
        _ => mutate_checkpoint(room_dir, &mut args, identity),
    }
}

fn journal_tail(room_dir: &Path, args: &mut GoObject) -> Result<String, Failure> {
    let mut limit = args.int("limit");
    if limit <= 0 {
        limit = 20;
    }
    let limit = usize::try_from(limit).unwrap_or(usize::MAX);
    let mut events =
        symroom_core::journal::merge_all(room_dir).map_err(|error| error.to_string())?;
    if events.len() > limit {
        events.drain(..events.len() - limit);
    }
    if events.is_empty() {
        Ok("null".to_owned())
    } else {
        Ok(go_html_escape(
            &serde_json::to_string(&events).expect("journal events serialize"),
        ))
    }
}

/// Go `run.Wait` inside a per-call timeout context: the journal is read at
/// once and then every 500 ms like Go, and between two reads only the
/// cancellation flag is watched in short slices, so a cancelled stream stops
/// waiting like Go's `ctx.Done()`. `started` is the instant the call was read:
/// the deadline does not restart for a call that waited in the scheduler queue.
fn run_wait(
    room_dir: &Path,
    args: &mut GoObject,
    cancelled: &AtomicBool,
    started: Instant,
) -> Result<String, Failure> {
    let run_id = args.string("run_id");
    let mut seconds = args.float("timeout_seconds");
    if args.failed || run_id.is_empty() {
        return Err("run_id is required".into());
    }
    if seconds <= 0.0 {
        seconds = 30.0;
    }
    let timeout =
        Duration::try_from_secs_f64(seconds).unwrap_or(Duration::from_secs(u32::MAX.into()));
    loop {
        // One journal read: a zero timeout makes `runs::wait` answer at once.
        match symroom_core::runs::wait(room_dir, &run_id, Duration::ZERO) {
            Ok(run) => {
                return Ok(go_html_escape(
                    &serde_json::to_string(&run).expect("run serializes"),
                ));
            }
            Err(symroom_core::runs::RunWaitError::Cancelled) => {
                return Err("run was denied: run cancelled".into());
            }
            Err(symroom_core::runs::RunWaitError::Denied) => {
                let error = symroom_core::runs::get(room_dir, &run_id)
                    .map(|run| run.error.unwrap_or_default())
                    .unwrap_or_default();
                return Err(format!("run was denied: {error}").into());
            }
            Err(symroom_core::runs::RunWaitError::Timeout) => {
                if cancelled.load(Ordering::SeqCst) {
                    return Err("context canceled".into());
                }
                let remaining = timeout.saturating_sub(started.elapsed());
                if remaining.is_zero() {
                    return Err("wait timed out before approval decision".into());
                }
                // Go polls every 500 ms; a journal read per 100 ms slice made
                // hundreds of concurrent waits miss their deadline on a small
                // host.
                let next_read = Instant::now() + remaining.min(Duration::from_millis(500));
                while !cancelled.load(Ordering::SeqCst) {
                    let pause = next_read.saturating_duration_since(Instant::now());
                    if pause.is_zero() {
                        break;
                    }
                    thread::sleep(pause.min(Duration::from_millis(100)));
                }
            }
        }
    }
}

/// Go formats an OS error as `<op> <path>: <strerror>`; the shared formatting
/// lives in `symroom_core::goio`.
fn go_io_error(operation: &str, path: &Path, error: &io::Error) -> String {
    goio::path_error_text(operation, path, error)
}

/// Reads like Go's `os.ReadFile`, naming the failing operation. A directory
/// opens (on Windows via backup semantics, as Go does) and then fails in
/// `read`, so Go reports `read <dir>: ...` rather than an `open` failure.
fn go_read_file(path: &Path) -> Result<Vec<u8>, (&'static str, io::Error)> {
    let mut file = goio::open_raw(path).map_err(|error| ("open", error))?;
    let mut contents = Vec::new();
    io::Read::read_to_end(&mut file, &mut contents).map_err(|error| ("read", error))?;
    Ok(contents)
}

/// Go `room.ReadRoomConfig`: the shared lenient scanner.
fn read_room_config(room_dir: &Path) -> Result<symroom_core::room_config::RoomConfig, String> {
    symroom_core::room_config::read(room_dir)
}

fn mutate_note(
    room_dir: &Path,
    args: &mut GoObject,
    identity: Option<&symroom_core::identity::Identity>,
) -> Result<String, Failure> {
    let text = args.string("text");
    if args.failed || text.is_empty() {
        return Err("text is required".into());
    }
    let room = read_room_config(room_dir)?.id;
    let stats =
        symroom_core::journal::read_journal_stats(room_dir).map_err(|error| error.to_string())?;
    let identity = identity.ok_or(Failure::Panic)?;
    if stats
        .member_state
        .members
        .get(&identity.member_id)
        .is_some_and(|member| member.role == "observer")
    {
        return Err("observer role has read-only access".into());
    }
    let author = symroom_core::journal::author_stats(room_dir, &identity.member_id)
        .map_err(|error| error.to_string())?;
    let body = go_body(&json!({"text": text}))?;
    let event = append_signed(
        room_dir,
        identity,
        room,
        unique_event_id(),
        "note.posted",
        body,
        author.seq + 1,
        author.prev,
        stats.max_lamport + 1,
        symroom_core::event::format_timestamp(time::OffsetDateTime::now_utc()),
    )?;
    Ok(event_text(&event))
}

/// Go `MakeRelativePath`: absolute, lexically cleaned, relative to the root.
fn make_relative_path(target: &Path, root: &Path) -> Result<String, String> {
    let absolute = |path: &Path| -> Result<PathBuf, String> {
        if path.is_absolute() {
            Ok(lexical_normalize(path))
        } else {
            std::env::current_dir()
                .map(|cwd| lexical_normalize(&cwd.join(path)))
                .map_err(|error| error.to_string())
        }
    };
    let target = absolute(target)?;
    let root = absolute(root)?;
    let rel = target
        .strip_prefix(&root)
        .map_err(|_| "path is outside artifact root".to_owned())?;
    let rel = if rel.as_os_str().is_empty() {
        ".".to_owned()
    } else {
        rel.to_string_lossy().into_owned()
    };
    if rel.starts_with("..") {
        return Err("path is outside artifact root".to_owned());
    }
    Ok(rel)
}

/// Go `filepath.Join(root, relative)`: relative parts never escape via a
/// leading separator.
fn join_under(root: &Path, relative: &str) -> PathBuf {
    lexical_normalize(&root.join(relative.trim_start_matches('/')))
}

fn mutate_artifact(
    room_dir: &Path,
    artifact_root: &Path,
    args: &mut GoObject,
    identity: Option<&symroom_core::identity::Identity>,
    search_path: Option<&OsStr>,
) -> Result<String, Failure> {
    let path = args.string("path");
    let title = args.string("title");
    if args.failed || path.is_empty() {
        return Err("path is required".into());
    }
    let artifact_root = if artifact_root.as_os_str().is_empty() {
        room_dir
    } else {
        artifact_root
    };
    let rel = make_relative_path(Path::new(&path), artifact_root)?;
    let absolute = join_under(artifact_root, &rel);
    let contents = go_read_file(&absolute).map_err(|(operation, error)| {
        format!(
            "compute sha256: {}",
            go_io_error(operation, &absolute, &error)
        )
    })?;
    let hash = hex::encode(Sha256::digest(contents));
    let digest = hex::encode(Sha256::digest(format!("{rel}{hash}").as_bytes()));
    let artifact_id = format!("art_{}", &digest[..16]);
    let title = if title.is_empty() {
        Path::new(&rel)
            .file_name()
            .unwrap_or_default()
            .to_string_lossy()
            .into_owned()
    } else {
        title
    };
    // Go `artifact.Link` consults `symdesk inspect` (one second deadline) before
    // it dereferences the identity, so the lookup also runs when there is none.
    let symdesk_id = crate::symdesk_inspect::inspect_symdesk_in(&absolute, search_path);
    let identity = identity.ok_or(Failure::Panic)?;
    let body = go_body(
        &json!({"artifact_id":artifact_id,"path":rel,"sha256":hash,"title":title,"symdesk_id":symdesk_id}),
    )?;
    // Go leaves `ts` empty here: only `room.PostNote` stamps a time.
    let event = append_signed(
        room_dir,
        identity,
        "rm_test".to_owned(),
        format!("ev_{}", &artifact_id[4..]),
        "artifact.linked",
        body,
        0,
        String::new(),
        0,
        String::new(),
    )?;
    Ok(event_text(&event))
}

fn mutate_run(
    room_dir: &Path,
    args: &mut GoObject,
    identity: Option<&symroom_core::identity::Identity>,
) -> Result<String, Failure> {
    let title = args.string("title");
    let plan_file = args.string("plan_file");
    let adapter = args.string("adapter");
    if args.failed || title.is_empty() {
        return Err("title is required".into());
    }
    read_room_config(room_dir)?;
    let identity = identity.ok_or(Failure::Panic)?;
    let event = symroom_core::runs::request(room_dir, &title, &plan_file, &adapter, identity)
        .map_err(|error| error.to_string())?;
    Ok(event_text(&event))
}

fn mutate_checkpoint(
    room_dir: &Path,
    args: &mut GoObject,
    identity: Option<&symroom_core::identity::Identity>,
) -> Result<String, Failure> {
    let run_id = args.string("run_id");
    let question = args.string("question");
    if args.failed || run_id.is_empty() || question.is_empty() {
        return Err("run_id and question are required".into());
    }
    let room_id = read_room_config(room_dir)?.id;
    let identity = identity.ok_or(Failure::Panic)?;
    let checkpoint_id = format!("chk_{}", &unique_event_id()[3..19]);
    let body =
        go_body(&json!({"checkpoint_id":checkpoint_id,"run_id":run_id,"question":question}))?;
    let event = append_signed(
        room_dir,
        identity,
        room_id,
        format!("ev_{}", &checkpoint_id[4..]),
        "checkpoint.requested",
        body,
        0,
        String::new(),
        0,
        // Go `run.RequestCheckpoint` leaves `ts` empty.
        String::new(),
    )?;
    Ok(event_text(&event))
}

fn go_body(value: &Value) -> Result<Box<RawValue>, String> {
    // `json.Marshal(map[string]string{...})`: sorted keys, HTML-safe strings.
    RawValue::from_string(go_marshal_string(value)).map_err(|error| error.to_string())
}

fn event_text(event: &symroom_core::event::Event) -> String {
    go_html_escape(&serde_json::to_string(event).expect("event serializes"))
}

#[expect(
    clippy::too_many_arguments,
    reason = "Go event fields are explicit at each tool"
)]
fn append_signed(
    room_dir: &Path,
    identity: &symroom_core::identity::Identity,
    room: String,
    id: String,
    kind: &str,
    body: Box<serde_json::value::RawValue>,
    seq: u64,
    prev: String,
    lamport: u64,
    ts: String,
) -> Result<symroom_core::event::Event, String> {
    let mut event = symroom_core::event::Event {
        v: symroom_core::event::CURRENT_VERSION,
        id,
        room,
        author: identity.member_id.clone(),
        seq,
        prev,
        lamport,
        ts,
        kind: kind.to_owned(),
        body,
        sig: None,
    };
    if seq == 0 {
        let author = symroom_core::journal::author_stats(room_dir, &identity.member_id)
            .map_err(|error| error.to_string())?;
        event.seq = author.seq + 1;
        event.prev = author.prev;
        let stats = symroom_core::journal::read_journal_stats(room_dir)
            .map_err(|error| error.to_string())?;
        event.lamport = stats.max_lamport + 1;
    }
    event.sign(identity).map_err(|error| error.to_string())?;
    symroom_core::journal::append_event(room_dir, &event).map_err(|error| error.to_string())?;
    Ok(event)
}

fn lexical_normalize(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for component in path.components() {
        match component {
            std::path::Component::CurDir => {}
            std::path::Component::ParentDir => {
                out.pop();
            }
            other => out.push(other.as_os_str()),
        }
    }
    out
}

fn unique_event_id() -> String {
    static NEXT: AtomicU64 = AtomicU64::new(0);
    let nonce = NEXT.fetch_add(1, Ordering::Relaxed);
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let digest = Sha256::digest(format!("{stamp}:{}:{nonce}", std::process::id()).as_bytes());
    format!("ev_{}", &hex::encode(digest)[..20])
}

#[derive(Serialize)]
struct RoomConfigView {
    schema_version: i32,
    id: String,
    created: String,
    root_pubkey: String,
    root_event: String,
}

#[derive(Serialize)]
struct RoomStatus {
    max_lamport: u64,
    room: RoomConfigView,
}

fn room_status(room_dir: &Path) -> Result<String, String> {
    let config = read_room_config(room_dir)?;
    let stats =
        symroom_core::journal::read_journal_stats(room_dir).map_err(|error| error.to_string())?;
    let rendered = serde_json::to_string(&RoomStatus {
        max_lamport: stats.max_lamport,
        room: RoomConfigView {
            schema_version: 0,
            id: config.id,
            created: config.created,
            root_pubkey: config.root_pubkey,
            root_event: config.root_event,
        },
    })
    .map_err(|error| error.to_string())?;
    Ok(go_html_escape(&rendered))
}

#[derive(Serialize)]
struct ArtifactRef {
    id: String,
    path: String,
    sha256: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    title: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    symdesk_id: String,
    status: String,
}

/// Go `json.Unmarshal(ev.Body, &struct{string fields})`; `None` when Go would
/// report an error (and the event is therefore skipped).
fn decode_body_strings(body: &str, names: &[&str]) -> Option<Vec<String>> {
    let mut object = GoObject::decode(Some(body));
    let values = names.iter().map(|name| object.string(name)).collect();
    (!object.failed).then_some(values)
}

fn artifact_list(room_dir: &Path, artifact_root: &Path) -> Result<String, String> {
    let artifact_root = if artifact_root.as_os_str().is_empty() {
        room_dir
    } else {
        artifact_root
    };
    let events = symroom_core::journal::merge_all(room_dir).map_err(|error| error.to_string())?;
    let mut active = BTreeMap::<String, (String, String, String, String)>::new();
    for event in events {
        match event.kind.as_str() {
            "artifact.linked" => {
                if let Some(fields) = decode_body_strings(
                    event.body.get(),
                    &["artifact_id", "path", "sha256", "title", "symdesk_id"],
                ) && let [id, path, hash, title, symdesk_id] = &fields[..]
                {
                    active.insert(
                        id.clone(),
                        (
                            path.clone(),
                            hash.clone(),
                            title.clone(),
                            symdesk_id.clone(),
                        ),
                    );
                }
            }
            "artifact.unlinked" => {
                if let Some(fields) = decode_body_strings(event.body.get(), &["artifact_id"]) {
                    active.remove(&fields[0]);
                }
            }
            _ => {}
        }
    }
    if active.is_empty() {
        return Ok("null".to_owned());
    }
    let refs = active
        .into_iter()
        .map(|(id, (path, expected_hash, title, symdesk_id))| {
            let file_path = join_under(artifact_root, &path);
            let status = match fs::read(&file_path) {
                Ok(bytes) => {
                    if hex::encode(Sha256::digest(&bytes)) == expected_hash {
                        "ok"
                    } else {
                        "modified"
                    }
                }
                Err(error) if error.kind() == io::ErrorKind::NotFound => "missing",
                Err(_) => "error",
            };
            ArtifactRef {
                id,
                path,
                sha256: expected_hash,
                title,
                symdesk_id,
                status: status.to_owned(),
            }
        })
        .collect::<Vec<_>>();
    Ok(go_html_escape(
        &serde_json::to_string(&refs).expect("artifact refs serialize"),
    ))
}

#[cfg(test)]
mod go_io_tests {
    use super::{go_io_error, go_read_file};
    use std::io;
    use symroom_core::goio::os_message as go_os_message;

    #[test]
    fn os_messages_follow_the_go_unix_wording() {
        assert_eq!(
            go_os_message(&io::Error::from_raw_os_error(2)),
            "no such file or directory"
        );
        assert_eq!(
            go_os_message(&io::Error::from_raw_os_error(21)),
            "is a directory"
        );
    }

    #[test]
    fn missing_file_and_directory_reads_name_go_operations() {
        let root = std::env::temp_dir().join(format!("symroom-go-io-{}", std::process::id()));
        std::fs::create_dir_all(&root).unwrap();
        let missing = root.join("missing.txt");
        let (operation, error) = go_read_file(&missing).unwrap_err();
        assert_eq!(operation, "open");
        let expected = "no such file or directory";
        assert_eq!(
            go_io_error(operation, &missing, &error),
            format!("open {}: {expected}", missing.display())
        );
        let (operation, error) = go_read_file(&root).unwrap_err();
        assert_eq!(operation, "read");
        let expected = "is a directory";
        assert_eq!(
            go_io_error(operation, &root, &error),
            format!("read {}: {expected}", root.display())
        );
        std::fs::remove_dir_all(root).unwrap();
    }
}
