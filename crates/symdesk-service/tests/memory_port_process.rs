//! `ProcessPort` is the frozen adapter behind the port (plan P3): the argv it
//! sends and the results it returns are those of `memory.rs`, and the
//! provenance the embedded backend records is not sent to the process.
#![cfg(unix)]

use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};

use symdesk_core::compose::Resolver;
use symdesk_service::{
    memory,
    memory_port::{MemoryPort, ProcessPort, Provenance},
};

/// Serializes write-then-exec of the fake tool, as in compose_memory.rs and
/// ai_compose.rs: a fork in the other test thread can inherit this thread's
/// still-open script descriptor, and Linux then refuses the exec with ETXTBSY
/// (main run 46893715977). Nothing is retried and no assertion is relaxed.
static EXEC: std::sync::Mutex<()> = std::sync::Mutex::new(());

fn exec_lock() -> std::sync::MutexGuard<'static, ()> {
    EXEC.lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// A fake `symmemory` that logs its argv and answers the two calls under test.
fn fake_tool(name: &str) -> (Resolver, PathBuf) {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .expect("clock")
        .as_nanos();
    let root = std::env::temp_dir().join(format!(
        "symdesk-process-port-{name}-{}-{nanos}",
        std::process::id()
    ));
    let bin = root.join("bin");
    fs::create_dir_all(&bin).expect("bin");
    let log = root.join("argv.log");
    let script = format!(
        "#!/bin/sh\n\
         case \"$1 $2\" in\n\
           \"version --json\") exit 0 ;;\n\
         esac\n\
         {{ printf 'argv='; for a in \"$@\"; do printf '[%s]' \"$a\"; done; printf '\\n'; }} >> '{log}'\n\
         case \"$1 $2\" in\n\
           \"set --value\") printf '{{\"id\":\"m1\",\"content\":\"%s\",\"scope\":\"%s\",\"entities\":[\"e1\"]}}' \"$3\" \"$5\" ;;\n\
           \"entity list\") printf '[]' ;;\n\
         esac\n",
        log = log.display()
    );
    let tool = bin.join("symmemory");
    fs::write(&tool, script).expect("tool");
    fs::set_permissions(&tool, fs::Permissions::from_mode(0o700)).expect("mode");
    let resolver = Resolver {
        home: root.join("home").display().to_string(),
        symaira_bin: bin.display().to_string(),
        path: String::new(),
        cwd: bin.clone(),
        allow_relative_path: false,
    };
    (resolver, log)
}

fn argv(log: &Path) -> String {
    fs::read_to_string(log).unwrap_or_default()
}

#[test]
fn process_port_sends_the_frozen_argv_and_ignores_provenance() {
    let _exec = exec_lock();
    let (resolver, log) = fake_tool("set");
    let entities = vec!["Meeting m-200".to_owned()];
    let frozen = {
        let resolve = |name: &str| resolver.resolve(name);
        memory::set_memory(&resolve, "fact one", "project", &entities).expect("frozen set")
    };
    let frozen_argv = argv(&log);
    let _ = fs::remove_file(&log);

    let port = ProcessPort::new(resolver.clone());
    let through_port = port
        .set_memory(
            "fact one",
            "project",
            &entities,
            Provenance {
                source_ref: "meetings/confirmed.md",
            },
        )
        .expect("port set");

    assert_eq!(
        argv(&log),
        frozen_argv,
        "the same argv, with no provenance flags"
    );
    assert!(!argv(&log).contains("source_ref"));
    assert_eq!(through_port.id, frozen.id);
    assert_eq!(through_port.content, frozen.content);
    assert_eq!(through_port.scope, frozen.scope);
    assert_eq!(through_port.entities, frozen.entities);
}

#[test]
fn process_port_listing_is_the_frozen_adapter() {
    let _exec = exec_lock();
    let (resolver, _log) = fake_tool("list");
    let port = ProcessPort::new(resolver.clone());
    let resolve = |name: &str| resolver.resolve(name);
    let frozen = memory::list_entities(&resolve).expect("frozen list");
    let through_port = port.list_entities().expect("port list");
    assert_eq!(through_port, frozen);
    assert_eq!(port.backend(), "process");
}
