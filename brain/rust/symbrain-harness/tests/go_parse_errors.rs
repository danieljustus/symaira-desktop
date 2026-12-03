//! Replays Go-observed `harness list` parse results (#769 slice 2, item D1).
//!
//! `tests/fixtures/go_parse_errors.json` is recorded from the pinned Go oracle
//! by `scripts/config-harness-oracle/run.sh --record-parse-fixture`; each
//! case is one harness config and the `ConfigInventory` Go printed for it.

use std::path::Path;

use serde_json::Value;
use symbrain_harness::{list_for_env, lookup};

fn write_config(home: &Path, harness: &str, content: &[u8]) {
    let env = vec![
        ("HOME".to_owned(), home.to_string_lossy().into_owned()),
        (
            "XDG_CONFIG_HOME".to_owned(),
            home.join("xdg").to_string_lossy().into_owned(),
        ),
    ];
    let path = lookup(harness)
        .unwrap()
        .config_path_for("linux", &env)
        .unwrap();
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, content).unwrap();
}

fn decode_hex(text: &str) -> Vec<u8> {
    (0..text.len() / 2)
        .map(|index| u8::from_str_radix(&text[index * 2..index * 2 + 2], 16).unwrap())
        .collect()
}

fn inventory_for(home: &Path, harness: &str) -> Value {
    let env = vec![
        ("HOME".to_owned(), home.to_string_lossy().into_owned()),
        (
            "XDG_CONFIG_HOME".to_owned(),
            home.join("xdg").to_string_lossy().into_owned(),
        ),
    ];
    let inventory = list_for_env(None, "linux", &env);
    let entry = inventory
        .harnesses
        .iter()
        .find(|item| item.name.as_str() == harness)
        .unwrap();
    let mut value = serde_json::to_value(&entry.global).unwrap();
    value.as_object_mut().unwrap().remove("path");
    value
}

#[test]
fn go_recorded_parse_results_are_reproduced_without_a_go_binary() {
    let fixture: Value =
        serde_json::from_str(include_str!("fixtures/go_parse_errors.json")).unwrap();
    let cases = fixture["cases"].as_array().unwrap();
    assert!(cases.len() >= 200, "fixture shrank to {}", cases.len());
    let mut errors = 0;
    for case in cases {
        let harness = case["harness"].as_str().unwrap();
        let home = tempfile::tempdir().unwrap();
        write_config(
            home.path(),
            harness,
            &decode_hex(case["content_hex"].as_str().unwrap()),
        );
        let actual = inventory_for(home.path(), harness);
        assert_eq!(
            actual, case["expected"],
            "{} ({})",
            case["name"], case["family"]
        );
        errors += usize::from(actual.get("error").is_some());
    }
    assert!(
        errors >= 150,
        "fixture must contain parse errors, saw {errors}"
    );
}

#[test]
fn deeply_nested_json_is_parsed_and_dropped_without_overflowing_the_stack() {
    // Go's decoder has no nesting limit below its 8 MiB input cap.
    let depth = 200_000;
    let mut content = b"{\"a\":".to_vec();
    content.extend(std::iter::repeat_n(b'[', depth));
    content.extend(std::iter::repeat_n(b']', depth));
    content.push(b'}');
    let home = tempfile::tempdir().unwrap();
    write_config(home.path(), "claude", &content);
    let global = inventory_for(home.path(), "claude");
    assert_eq!(global["parsed"], true);
    assert!(global.get("error").is_none());

    let mut unterminated = b"{\"a\":".to_vec();
    unterminated.extend(std::iter::repeat_n(b'[', depth));
    write_config(home.path(), "claude", &unterminated);
    let global = inventory_for(home.path(), "claude");
    assert_eq!(
        global["error"],
        "harness: claude config is not valid json; refusing to edit a config symbrain cannot parse: parse json: EOF"
    );
}

#[test]
fn parse_error_messages_use_go_wording() {
    let cases: [(&str, &[u8], &str); 8] = [
        (
            "claude",
            b"{\"a\":}",
            "invalid character '}' looking for beginning of value",
        ),
        (
            "claude",
            b"{\"a\":1,}",
            "invalid character '}' looking for beginning of object key string",
        ),
        ("claude", b"{x", "invalid character 'x'"),
        ("claude", b"[1]", "expected {, got ["),
        (
            "claude",
            b"{} x",
            "unexpected trailing content after the top-level value",
        ),
        ("claude", b"{\"a\":tru", "unexpected EOF"),
        (
            "codex",
            b"a = x",
            "toml: line 1 (last key \"a\"): expected value but found \"x\" instead",
        ),
        (
            "codex",
            b"[a]\n[a]",
            "toml: line 2: Key 'a' has already been defined.",
        ),
    ];
    for (harness, content, detail) in cases {
        let home = tempfile::tempdir().unwrap();
        write_config(home.path(), harness, content);
        let format = if harness == "codex" { "toml" } else { "json" };
        assert_eq!(
            inventory_for(home.path(), harness)["error"],
            format!(
                "harness: {harness} config is not valid {format}; refusing to edit a config symbrain cannot parse: parse {format}: {detail}"
            )
        );
    }
}

/// Runs `body` on a thread with a deliberately small stack: any walk that
/// recurses in proportion to the nesting depth overflows it long before the
/// depths below are reached.
fn on_small_stack(body: impl FnOnce() + Send + 'static) {
    std::thread::Builder::new()
        .stack_size(256 * 1024)
        .spawn(body)
        .unwrap()
        .join()
        .expect("no stack overflow or panic on a small stack");
}

fn toml_global(content: &[u8]) -> Value {
    let home = tempfile::tempdir().unwrap();
    write_config(home.path(), "codex", content);
    inventory_for(home.path(), "codex")
}

#[test]
fn deeply_nested_toml_is_parsed_and_dropped_without_overflowing_the_stack() {
    on_small_stack(|| {
        let depth = 100_000;
        let mut content = b"a = ".to_vec();
        content.extend(std::iter::repeat_n(b'[', depth));
        content.extend(std::iter::repeat_n(b']', depth));
        content.push(b'\n');
        let arrays = toml_global(&content);
        assert_eq!(arrays["parsed"], true, "{arrays}");
        assert!(arrays.get("error").is_none());

        // Unterminated: the error is Go's, and the half-built tree is
        // dropped without recursion.
        let mut open = b"a = ".to_vec();
        open.extend(std::iter::repeat_n(b'[', depth));
        let global = toml_global(&open);
        assert_eq!(global["parsed"], false);
        assert!(
            global["error"].as_str().unwrap().contains("toml: line 1"),
            "{global}"
        );

        // Inline tables register a context per level (quadratic in Go too).
        let depth = 1_500;
        let mut tables = b"a = ".to_vec();
        for _ in 0..depth {
            tables.extend_from_slice(b"{a=");
        }
        tables.push(b'1');
        tables.extend(std::iter::repeat_n(b'}', depth));
        tables.push(b'\n');
        let tables = toml_global(&tables);
        assert_eq!(tables["parsed"], true, "{tables}");
        assert!(tables.get("error").is_none());
    });
}

#[test]
fn deeply_nested_toml_inline_tables_in_arrays_do_not_overflow_the_stack() {
    on_small_stack(|| {
        let depth = 1_500;
        let mut content = b"a = ".to_vec();
        for _ in 0..depth {
            content.extend_from_slice(b"[{a=");
        }
        content.push(b'1');
        for _ in 0..depth {
            content.extend_from_slice(b"}]");
        }
        content.push(b'\n');
        let global = toml_global(&content);
        assert_eq!(global["parsed"], true, "{global}");
        assert!(global.get("error").is_none());
    });
}

#[test]
fn long_toml_dotted_keys_parse_in_bounded_time() {
    // The parser used to copy the whole context and re-walk the mapping per
    // key component (cubic: 1000 components took ~37 s in release builds).
    let started = std::time::Instant::now();
    let mut content = vec![b'a'; 1];
    for _ in 1..2_000 {
        content.extend_from_slice(b".a");
    }
    content.extend_from_slice(b" = 1\n");
    let global = toml_global(&content);
    assert_eq!(global["parsed"], true, "{global}");
    assert!(
        started.elapsed() < std::time::Duration::from_secs(30),
        "dotted-key parse took {:?}",
        started.elapsed()
    );
}

#[test]
fn deeply_nested_json_documents_are_edited_and_marshalled_without_overflow() {
    use symbrain_harness::{Entry, SERVER_NAME, lookup, parse};
    on_small_stack(|| {
        // Marshal output grows with depth squared (indentation): keep it
        // near 18 MB like the reviewer's 3000-deep probe.
        let depth = 3_000;
        let mut content = b"{\"mcpServers\":{\"o\":{\"command\":\"x\"}},\"a\":".to_vec();
        content.extend(std::iter::repeat_n(b'[', depth));
        content.extend(std::iter::repeat_n(b']', depth));
        content.push(b'}');
        let harness = lookup("claude").unwrap();
        let mut document = parse(harness, &content).unwrap();
        document.set_server(SERVER_NAME, Entry::new("personal"));
        let out = document.marshal().unwrap();
        assert!(out.len() > 9_000_000, "unexpectedly small: {}", out.len());
        assert!(document.remove_server(SERVER_NAME));
        assert!(document.marshal().unwrap().len() > 9_000_000);
        drop(document);

        let mut objects = b"{\"a\":".to_vec();
        for _ in 0..depth {
            objects.extend_from_slice(b"{\"a\":");
        }
        objects.push(b'1');
        objects.extend(std::iter::repeat_n(b'}', depth + 1));
        let document = parse(harness, &objects).unwrap();
        assert_ne!(document.marshal().unwrap(), [] as [u8; 0]);
    });
}
