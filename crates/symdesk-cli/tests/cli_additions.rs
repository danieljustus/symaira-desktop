//! Post-oracle CLI additions (docs/rust-port/cli-additions.md): the product's
//! help documents are the Go recording plus exactly the declared additions.
//! The recording is never edited; these tests keep both sides honest.
#[path = "../../test-support/process_env.rs"]
mod process_env;
use process_env::IsolatedEnvironment;

#[path = "../src/cli_additions.rs"]
#[allow(dead_code)]
mod cli_additions;
use cli_additions::{Addition, FlagAddition, Help};

use serde::Deserialize;
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::{Path, PathBuf},
    process::Command,
    time::{SystemTime, UNIX_EPOCH},
};

/// Every addition the product declares. A new command shows up here in the
/// diff: (parent help key, name, group heading, short description).
const DECLARED: &[(&str, &str, &str, &str)] = &[
    (
        "",
        "room",
        "Maintenance Commands",
        "Project journal: signed rooms, notes, decisions and runs",
    ),
    (
        "meeting",
        "available",
        "Available Commands",
        "List Meet recordings that are not yet imported into the vault",
    ),
    (
        "meeting",
        "import",
        "Available Commands",
        "Import a Meet recording into the vault as a meeting note",
    ),
    (
        "meeting",
        "refresh",
        "Available Commands",
        "Preview (or apply) a re-export of a meeting note's transcript",
    ),
    (
        "meeting",
        "segments",
        "Available Commands",
        "List the time-coded transcript segments of a meeting note's recording",
    ),
    (
        "meeting",
        "speakers",
        "Available Commands",
        "List the speakers of a meeting note's recording with their labels",
    ),
    (
        "meeting",
        "speaker",
        "Available Commands",
        "Correct the speakers of a meeting note's recording",
    ),
    (
        "meeting speaker",
        "label",
        "Available Commands",
        "Assign a display label to a speaker",
    ),
    (
        "meeting speaker",
        "merge",
        "Available Commands",
        "Merge one speaker into another",
    ),
    (
        "meeting speaker",
        "reset",
        "Available Commands",
        "Discard all speaker edits of the recording",
    ),
    (
        "meeting speaker",
        "split",
        "Available Commands",
        "Split a segment away from its speaker",
    ),
    (
        "",
        "memory",
        "Maintenance Commands",
        "Inspect the memory backend Desktop uses",
    ),
    (
        "memory",
        "status",
        "Available Commands",
        "Show the selected memory backend, database and schema state",
    ),
];

/// Every flag the product adds to a recorded command (parent help key, long name,
/// usage line). A new flag shows up here in the diff.
const DECLARED_FLAGS: &[(&str, &str, &str)] = &[(
    "serve",
    "memory",
    "also serve Brain's memory sync API (loopback listener only; or SYMDESK_SERVE_MEMORY; default off)",
)];

const COBRA_HELP: &str = include_str!("../../../testdata/port/cli/cobra-help.json");
const COMMAND_TREE: &str = include_str!("../../../testdata/port/cli/symdesk-command-tree.json");
/// Names Cobra reserves or generates without listing them in the recorded tree.
const RESERVED: &[&str] = &["help", "completion", "__complete", "__completeNoDesc"];

#[derive(Deserialize)]
struct Frozen {
    help: BTreeMap<String, String>,
    completion: BTreeMap<String, String>,
    root_usage: String,
}

#[derive(Deserialize)]
struct Tree {
    commands: Vec<TreeNode>,
}

#[derive(Deserialize)]
struct TreeNode {
    path: String,
    #[serde(default)]
    aliases: Vec<String>,
}

fn frozen() -> Frozen {
    serde_json::from_str(COBRA_HELP).expect("Go-recorded documents")
}

fn add(parent: &str, name: &str, group: &str, short: &str) -> Addition {
    Addition {
        parent: parent.to_owned(),
        name: name.to_owned(),
        group: group.to_owned(),
        short: short.to_owned(),
        help: Help::Text {
            text: format!("{short}\n"),
        },
        new_group: false,
    }
}

/// Cobra's list line: name padded to 11, one space, short.
fn line(name: &str, short: &str) -> String {
    format!("  {name:<11} {short}")
}

/// The list lines declared for the document of one parent node.
fn lines_of(parent: &str) -> Vec<String> {
    DECLARED
        .iter()
        .filter(|(declared_parent, ..)| *declared_parent == parent)
        .map(|(_, name, _, short)| line(name, short))
        .collect()
}

/// The declared parents that are recorded documents (an added group such as
/// `meeting speaker` lists its subcommands in its own text).
fn frozen_parents(frozen: &Frozen) -> BTreeSet<&'static str> {
    DECLARED
        .iter()
        .map(|d| d.0)
        .filter(|parent| frozen.help.contains_key(*parent))
        .collect()
}

#[test]
fn the_declared_additions_are_exactly_the_reviewed_list() {
    let actual: Vec<(&str, &str, &str, &str)> = cli_additions::declared()
        .iter()
        .map(|a| {
            (
                a.parent.as_str(),
                a.name.as_str(),
                a.group.as_str(),
                a.short.as_str(),
            )
        })
        .collect();
    assert_eq!(actual, DECLARED);
}

#[test]
fn declared_additions_never_shadow_a_frozen_command_or_key() {
    let frozen = frozen();
    let tree: Tree = serde_json::from_str(COMMAND_TREE).expect("Go-recorded tree");
    for a in cli_additions::declared() {
        // A recorded node, or the group another addition declares (`meeting speaker`).
        let under_addition = DECLARED.iter().any(|(parent, name, ..)| {
            let path = if parent.is_empty() {
                (*name).to_owned()
            } else {
                format!("{parent} {name}")
            };
            path == a.parent
        });
        assert!(
            frozen.help.contains_key(&a.parent) || under_addition,
            "{}: parent is neither a frozen help key nor a declared group",
            a.name
        );
        let key = if a.parent.is_empty() {
            a.name.clone()
        } else {
            format!("{} {}", a.parent, a.name)
        };
        assert!(!frozen.help.contains_key(&key), "{key} is a frozen key");
        let prefix = if a.parent.is_empty() {
            "symdesk ".to_owned()
        } else {
            format!("symdesk {} ", a.parent)
        };
        for node in &tree.commands {
            assert_ne!(node.path, format!("{prefix}{}", a.name), "{key} is frozen");
            if let Some(rest) = node.path.strip_prefix(&prefix)
                && !rest.contains(' ')
            {
                assert!(
                    !node.aliases.contains(&a.name),
                    "{key} is an alias of {}",
                    node.path
                );
            }
        }
        assert!(!RESERVED.contains(&a.name.as_str()), "{key} is reserved");
        let heading = format!("{}:", a.group);
        if let Some(doc) = frozen.help.get(&a.parent) {
            assert!(
                doc.lines().any(|l| l == heading),
                "{key}: no `{heading}` list in the frozen `{}` document",
                a.parent
            );
        }
    }
}

#[test]
fn shadowing_or_malformed_additions_are_rejected() {
    let frozen = frozen();
    let root = &frozen.help[""];
    for (parent, name, group) in [
        ("", "ls", "Vault Commands"),        // existing command
        ("", "ls", "Maintenance Commands"),  // existing, other group
        ("", "help", "Additional Commands"), // generated command
        ("meeting", "list", "Available Commands"),
        ("", "room", "No Such Commands"), // missing list
    ] {
        let doc = &frozen.help[parent];
        let result = cli_additions::augment(parent, doc, &[add(parent, name, group, "x")]);
        assert!(result.is_err(), "{parent}/{name}/{group} must be rejected");
    }
    // A parent that is not a frozen document.
    let mut help = frozen.help.clone();
    let mut usage = frozen.root_usage.clone();
    let result = cli_additions::apply(
        &mut help,
        &mut usage,
        &[add("no such node", "x", "Available Commands", "x")],
    );
    assert!(result.is_err());
    // Malformed declarations never load.
    for json in [
        r#"{"schema_version":2,"additions":[]}"#,
        r#"{"schema_version":1,"additions":[{"parent":"","name":"a b","group":"G Commands","short":"s","help":{"source":"symroom"}}]}"#,
        r#"{"schema_version":1,"additions":[{"parent":"","name":"-x","group":"G Commands","short":"s","help":{"source":"symroom"}}]}"#,
        r#"{"schema_version":1,"additions":[{"parent":"","name":"x","group":"G Commands","short":"","help":{"source":"symroom"}}]}"#,
        r#"{"schema_version":1,"additions":[{"parent":"meeting","name":"x","group":"Available Commands","short":"s","help":{"source":"symroom"}}]}"#,
        r#"{"schema_version":1,"additions":[{"parent":"","name":"x","group":"G Commands","short":"s","help":{"source":"text","text":"no newline"}}]}"#,
        r#"{"schema_version":1,"additions":[{"parent":"","name":"x","group":"G Commands","short":"s","help":{"source":"symroom"},"extra":1}]}"#,
    ] {
        assert!(cli_additions::parse(json).is_err(), "accepted: {json}");
    }
    assert!(root.contains("Maintenance Commands:"));
}

#[test]
fn a_subcommand_under_a_frozen_node_is_listed_in_order_and_repadded() {
    let frozen = frozen();
    let meeting = &frozen.help["meeting"];
    let import = add(
        "meeting",
        "import",
        "Available Commands",
        "Import a meeting folder",
    );
    let produced = cli_additions::augment("meeting", meeting, &[import]).expect("insert");
    let expected = meeting.replace(
        "  list        List imported",
        &format!(
            "{}\n  list        List imported",
            line("import", "Import a meeting folder")
        ),
    );
    assert_ne!(expected, *meeting);
    assert_eq!(produced, expected);
    // A name longer than Cobra's minimum padding widens every entry.
    let wide = add(
        "meeting",
        "segments-of-a-meeting",
        "Available Commands",
        "Wide",
    );
    let produced = cli_additions::augment("meeting", meeting, &[wide]).expect("insert");
    let width = "segments-of-a-meeting".len();
    for entry in ["list", "participant", "publish", "review", "show"] {
        let before = meeting
            .lines()
            .find(|l| l.starts_with(&format!("  {entry} ")))
            .expect("frozen entry");
        let shorts = before
            .split_whitespace()
            .skip(1)
            .collect::<Vec<_>>()
            .join(" ");
        let after = produced
            .lines()
            .find(|l| l.starts_with(&format!("  {entry} ")))
            .expect("entry kept");
        assert_eq!(after, format!("  {entry:<width$} {shorts}"));
    }
    assert!(produced.contains(&format!("  {:<width$} Wide\n", "segments-of-a-meeting")));
    // Everything that is not part of a list stays as recorded.
    let strip = |text: &str| {
        text.lines()
            .filter(|l| !l.starts_with("  ") || l.starts_with("  -"))
            .collect::<Vec<_>>()
            .join("\n")
    };
    assert_eq!(strip(&produced), strip(meeting));
}

#[test]
fn text_help_of_an_added_subcommand_is_found_by_its_path() {
    let import = add("meeting", "import", "Available Commands", "Import");
    let room = cli_additions::declared()
        .iter()
        .find(|a| a.name == "room")
        .expect("room")
        .clone();
    let additions = [import.clone(), room.clone()];
    let words = |text: &str| text.split(' ').map(str::to_owned).collect::<Vec<_>>();
    let found = cli_additions::find_help(&additions, &words("meeting import")).expect("found");
    assert_eq!((found.0, found.1), (&import, 2));
    let found = cli_additions::find_help(&additions, &words("room note")).expect("found");
    assert_eq!((found.0, found.1), (&room, 1));
    assert!(cli_additions::find_help(&additions, &words("meeting")).is_none());
    assert!(cli_additions::find_help(&additions, &words("meeting list")).is_none());
    assert!(cli_additions::find_help(&additions, &words("ls")).is_none());
}

#[test]
fn untouched_documents_are_byte_identical_and_touched_ones_differ_by_declared_lines_only() {
    let frozen = frozen();
    let mut help = frozen.help.clone();
    let mut usage = frozen.root_usage.clone();
    cli_additions::apply(&mut help, &mut usage, cli_additions::declared()).expect("apply");
    let parents: BTreeSet<&str> = frozen_parents(&frozen);
    assert_eq!(help.len(), frozen.help.len(), "no key added or removed");
    let mut touched = 0;
    for (key, doc) in &frozen.help {
        if parents.contains(key.as_str()) {
            touched += 1;
            let lines = lines_of(key);
            let kept: Vec<&str> = help[key]
                .split('\n')
                .filter(|l| !lines.iter().any(|x| x == l))
                .collect();
            assert_eq!(
                kept.join("\n"),
                *doc,
                "{key}: more than the declared lines changed"
            );
            assert_eq!(
                help[key].split('\n').count(),
                doc.split('\n').count() + lines.len()
            );
        } else {
            assert_eq!(
                &help[key], doc,
                "{key}: not an addition target, must stay frozen"
            );
        }
    }
    assert_eq!(touched, parents.len());
    let lines = lines_of("");
    let kept: Vec<&str> = usage
        .split('\n')
        .filter(|l| !lines.iter().any(|x| x == l))
        .collect();
    assert_eq!(kept.join("\n"), frozen.root_usage);
    // The root document gets `memory` between `meeting` and `recipe` and `room`
    // between `retention` and `sidecar`, nowhere else.
    let meeting_anchor = "  meeting     Import and review SymMeet meeting artifacts\n";
    let memory = format!(
        "{}\n",
        line("memory", "Inspect the memory backend Desktop uses")
    );
    let anchor = "  retention   Evaluate and apply document retention rules\n";
    let room = format!(
        "{}\n",
        line(
            "room",
            "Project journal: signed rooms, notes, decisions and runs"
        )
    );
    for (frozen_doc, product) in [(&frozen.help[""], &help[""]), (&frozen.root_usage, &usage)] {
        assert_eq!(
            *product,
            frozen_doc
                .replace(meeting_anchor, &format!("{meeting_anchor}{memory}"))
                .replace(anchor, &format!("{anchor}{room}"))
        );
        assert_ne!(product, frozen_doc);
    }
}

/// The flag list lines declared for the document `doc` of `parent`: Cobra's
/// layout (`      --name` padded to the recorded name column, three spaces, usage).
fn flag_lines_of(parent: &str, doc: &str) -> Vec<String> {
    let width = name_column(doc);
    DECLARED_FLAGS
        .iter()
        .filter(|(declared_parent, ..)| *declared_parent == parent)
        .map(|(_, name, usage)| format!("      {:<width$}   {usage}", format!("--{name}")))
        .collect()
}

/// The width of the name column of a document's `Flags:` list (the longest
/// `--name [type]`, after the six-character indent and shorthand column).
fn name_column(doc: &str) -> usize {
    flags_block(doc)
        .iter()
        .map(|entry| entry[6..].split("   ").next().unwrap().len())
        .max()
        .unwrap()
}

/// The lines of the `Flags:` list of a Cobra document.
fn flags_block(doc: &str) -> Vec<&str> {
    let mut lines = doc.split('\n').skip_while(|line| *line != "Flags:").skip(1);
    let mut block = Vec::new();
    for line in lines.by_ref() {
        if line.is_empty() {
            break;
        }
        block.push(line);
    }
    block
}

fn scratch() -> PathBuf {
    // The clock alone can repeat within one process (macOS keeps microseconds),
    // and parallel tests sharing a root delete each other's files on cleanup.
    static NEXT: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
    let root = std::env::temp_dir().join(format!(
        "symdesk-additions-{}-{}-{}",
        std::process::id(),
        NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed),
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    fs::create_dir_all(&root).unwrap();
    root
}

struct Run {
    code: Option<i32>,
    stdout: Vec<u8>,
    stderr: Vec<u8>,
}

fn run(root: &Path, args: &[&str]) -> Run {
    let output = Command::new(env!("CARGO_BIN_EXE_symdesk"))
        .current_dir(root)
        .isolated_env()
        .env("HOME", root)
        .env("USERPROFILE", root)
        .env("XDG_CONFIG_HOME", root.join("config"))
        .env("XDG_DATA_HOME", root.join("data"))
        .env("XDG_CACHE_HOME", root.join("cache"))
        .env("TZ", "UTC")
        .env("LANG", "C")
        .env("LC_ALL", "C")
        .env("PATH", root)
        .args(args)
        .output()
        .expect("run symdesk");
    Run {
        code: output.status.code(),
        stdout: output.stdout,
        stderr: output.stderr,
    }
}

#[test]
fn product_help_is_the_recording_plus_the_declared_additions() {
    let frozen = frozen();
    let root = scratch();
    let lines = lines_of("");
    let parents: BTreeSet<&str> = frozen_parents(&frozen);
    let flag_parents: BTreeSet<&str> = DECLARED_FLAGS.iter().map(|flag| flag.0).collect();
    let mut checked = 0;
    for (key, doc) in &frozen.help {
        let words: Vec<&str> = key.split(' ').filter(|w| !w.is_empty()).collect();
        let by_help = [&["help"][..], &words].concat();
        let by_flag = [&words[..], &["--help"][..]].concat();
        for args in [by_help, by_flag] {
            let observed = run(&root, &args);
            let stdout = String::from_utf8(observed.stdout).expect("utf-8");
            assert_eq!(observed.code, Some(0), "{args:?} exit");
            if parents.contains(key.as_str()) {
                // Only the declared lines may differ from the recording.
                let lines = lines_of(key);
                let kept: Vec<&str> = stdout
                    .split('\n')
                    .filter(|l| !lines.iter().any(|x| x == l))
                    .collect();
                // The root document of `--help` carries the program's own `-h` and
                // `-v` flag lines, which the recording has too: compare whole.
                assert_eq!(kept.join("\n"), *doc, "{args:?}");
                for declared in &lines {
                    assert_eq!(stdout.matches(declared.as_str()).count(), 1, "{args:?}");
                }
            } else if flag_parents.contains(key.as_str()) {
                // Only the declared flag lines may differ from the recording
                // (the name column of the recorded document is not widened).
                let lines = flag_lines_of(key, doc);
                let kept: Vec<&str> = stdout
                    .split('\n')
                    .filter(|l| !lines.iter().any(|x| x == l))
                    .collect();
                assert_eq!(kept.join("\n"), *doc, "{args:?}");
                for declared in &lines {
                    assert_eq!(stdout.matches(declared.as_str()).count(), 1, "{args:?}");
                }
            } else {
                assert_eq!(stdout, *doc, "{args:?}: must equal the Go recording");
            }
            assert!(observed.stderr.is_empty(), "{args:?} stderr");
            checked += 1;
        }
    }
    assert_eq!(checked, 2 * frozen.help.len());
    // Bare `symdesk` prints the root document, `help <unknown>` the root usage.
    let bare = run(&root, &[]);
    let bare = String::from_utf8(bare.stdout).unwrap();
    assert!(lines_of("").iter().all(|l| bare.contains(l.as_str())));
    let unknown = run(&root, &["help", "not-a-command"]);
    let stderr = String::from_utf8(unknown.stderr).unwrap();
    let kept: Vec<&str> = stderr
        .split('\n')
        .filter(|l| !lines.iter().any(|x| x == l))
        .collect();
    assert_eq!(
        kept.join("\n"),
        format!(
            "Unknown help topic [`not-a-command`]\n{}",
            frozen.root_usage
        )
    );
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn completion_scripts_stay_the_go_recording() {
    // Cobra's generated scripts are generic and dynamic: they contain no
    // command name, so an addition cannot appear in them and they stay frozen.
    let frozen = frozen();
    let root = scratch();
    assert_eq!(frozen.completion.len(), 8);
    for (key, script) in &frozen.completion {
        let shell = key.trim_end_matches("-no-descriptions");
        let mut args = vec!["completion", shell];
        if key.ends_with("-no-descriptions") {
            args.push("--no-descriptions");
        }
        let observed = run(&root, &args);
        assert_eq!(observed.code, Some(0), "{key}");
        assert_eq!(observed.stdout, script.as_bytes(), "{key}");
        // Root commands are the ones a script could name; the words of added
        // `meeting` subcommands are ordinary English in Cobra's generic text.
        for (_, name, _, _) in DECLARED.iter().filter(|declared| declared.0.is_empty()) {
            assert!(!script.contains(&format!(" {name} ")), "{key}");
        }
    }
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn help_room_prints_the_journals_own_usage() {
    let root = scratch();
    for rest in [&[][..], &["note"][..], &["verify"][..]] {
        let by_help = run(&root, &[&["help", "room"][..], rest].concat());
        let direct = run(&root, &[&["room"][..], rest, &["--help"][..]].concat());
        assert_eq!(by_help.stdout, direct.stdout, "{rest:?}");
        assert_eq!(by_help.stderr, direct.stderr, "{rest:?}");
        assert_eq!(by_help.code, direct.code, "{rest:?}");
        // The journal prints a subcommand's flag usage on stderr.
        assert!(
            !(direct.stdout.is_empty() && direct.stderr.is_empty()),
            "{rest:?}"
        );
    }
    let usage = run(&root, &["help", "room"]);
    assert_eq!(usage.code, Some(0));
    assert!(
        usage
            .stdout
            .starts_with(b"symroom - room management and coordination tool")
    );
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn an_added_group_lists_its_subcommands_and_each_has_its_own_help() {
    let additions = cli_additions::declared();
    let group = additions
        .iter()
        .find(|a| a.parent == "meeting" && a.name == "speaker")
        .expect("meeting speaker");
    let Help::Text { text: group_text } = &group.help else {
        panic!("a text help")
    };
    let words = |text: &str| text.split(' ').map(str::to_owned).collect::<Vec<_>>();
    let members: Vec<&Addition> = additions
        .iter()
        .filter(|a| a.parent == "meeting speaker")
        .collect();
    assert_eq!(members.len(), 4);
    // Cobra's list: names alphabetical, padded to 11, same short as the entry.
    let mut sorted: Vec<&Addition> = members.clone();
    sorted.sort_by(|a, b| a.name.cmp(&b.name));
    let list: String = sorted
        .iter()
        .map(|a| format!("{}\n", line(&a.name, &a.short)))
        .collect();
    assert!(
        group_text.contains(&format!("Available Commands:\n{list}\nFlags:")),
        "{group_text}"
    );
    for member in members {
        let Help::Text { text } = &member.help else {
            panic!("a text help")
        };
        assert!(
            text.starts_with(&format!("{}\n\n", member.short)),
            "{}",
            member.name
        );
        assert!(
            text.contains(&format!(
                "\nUsage:\n  symdesk meeting speaker {} ",
                member.name
            )),
            "{}",
            member.name
        );
        // The longest declared path answers: `meeting speaker label`, not the group.
        let topics = words(&format!("meeting speaker {}", member.name));
        let found = cli_additions::find_help(additions, &topics).expect("found");
        assert_eq!((found.0, found.1), (member, 3));
    }
    let found = cli_additions::find_help(additions, &words("meeting speaker")).expect("group");
    assert_eq!((found.0, found.1), (group, 2));
}

#[test]
fn a_group_member_needs_a_declared_group_or_a_recorded_parent() {
    let frozen = frozen();
    let mut help = frozen.help.clone();
    let mut usage = frozen.root_usage.clone();
    let member = add("meeting group", "x", "Available Commands", "x");
    assert!(cli_additions::apply(&mut help, &mut usage, std::slice::from_ref(&member)).is_err());
    let group = add("meeting", "group", "Available Commands", "g");
    assert!(cli_additions::apply(&mut help, &mut usage, &[group, member]).is_ok());
}

fn flag(parent: &str, name: &str, usage: &str) -> FlagAddition {
    FlagAddition {
        parent: parent.to_owned(),
        name: name.to_owned(),
        usage: usage.to_owned(),
    }
}

#[test]
fn the_declared_flags_are_exactly_the_reviewed_list() {
    let actual: Vec<(&str, &str, &str)> = cli_additions::declared_flags()
        .iter()
        .map(|f| (f.parent.as_str(), f.name.as_str(), f.usage.as_str()))
        .collect();
    assert_eq!(actual, DECLARED_FLAGS);
}

#[test]
fn declared_flags_never_shadow_a_recorded_flag_and_are_not_offered_by_completion() {
    let tree: serde_json::Value = serde_json::from_str(COMMAND_TREE).expect("Go-recorded tree");
    let frozen = frozen();
    for f in cli_additions::declared_flags() {
        assert!(frozen.help.contains_key(&f.parent), "--{}: parent", f.name);
        let node = tree["commands"]
            .as_array()
            .unwrap()
            .iter()
            .find(|node| node["path"] == format!("symdesk {}", f.parent))
            .unwrap_or_else(|| panic!("--{}: no recorded command {}", f.name, f.parent));
        for list in ["local_flags", "persistent_flags"] {
            let names = node[list].as_array().cloned().unwrap_or_default();
            assert!(
                !names.iter().any(|flag| flag["name"] == f.name),
                "--{} shadows a recorded flag",
                f.name
            );
        }
        // Not in a completion script (they name no flag) and not offered by TAB:
        // completion stays the recording.
        let root = scratch();
        let observed = run(&root, &["__complete", &f.parent, "--"]);
        let stdout = String::from_utf8(observed.stdout).unwrap();
        assert!(!stdout.contains(&format!("--{}", f.name)), "{stdout}");
        assert!(stdout.contains("--listen"), "{stdout}");
        fs::remove_dir_all(root).unwrap();
    }
}

#[test]
fn flag_layout_round_trips_on_every_recorded_document() {
    // Re-rendering a recorded `Flags:` list around a probe flag must reproduce
    // the recording once the probe's line is dropped, so an insertion can only
    // differ from the recording by its own line. The probe is shorter than every
    // recorded name (the name column is not widened).
    let frozen = frozen();
    let mut rendered = 0;
    for (key, doc) in &frozen.help {
        if !doc.lines().any(|line| line == "Flags:") {
            continue;
        }
        let reinserted =
            cli_additions::augment_flags(key, doc, &[flag(key, "a", "probe")]).unwrap();
        assert_ne!(reinserted, *doc, "{key}");
        let removed: Vec<&str> = reinserted
            .split('\n')
            .filter(|line| !line.ends_with("   probe"))
            .collect();
        assert_eq!(removed.join("\n"), *doc, "{key}");
        rendered += 1;
    }
    assert!(rendered > 100, "only {rendered} documents compared");
}

#[test]
fn a_declared_flag_is_inserted_sorted_and_repads_a_short_column() {
    let frozen = frozen();
    let doc = &frozen.help["serve"];
    let all = cli_additions::declared_flags();
    let product = cli_additions::augment_flags("serve", doc, all).unwrap();
    assert_ne!(*doc, product);
    let names: Vec<&str> = flags_block(&product)
        .iter()
        .map(|entry| {
            entry
                .trim_start()
                .trim_start_matches("-h, ")
                .split(' ')
                .next()
                .unwrap()
        })
        .collect();
    let mut sorted = names.clone();
    sorted.sort_unstable();
    assert_eq!(names, sorted, "Cobra lists flags sorted by name");
    assert!(names.contains(&"--memory"));
    // Another document: a long new name widens every line of the list.
    let help = &frozen.help["worker"];
    let widened = cli_additions::augment_flags(
        "worker",
        help,
        &[flag("worker", "a-much-longer-switch-name-than-any", "long")],
    )
    .unwrap();
    let block = flags_block(&widened);
    let width = name_column(&widened);
    assert_eq!(width, "--a-much-longer-switch-name-than-any".len());
    let usage_columns: BTreeSet<usize> = block
        .iter()
        .map(|entry| {
            let rest = &entry[6..];
            let name = rest.split("   ").next().unwrap();
            // Padded to the column plus three spaces, then the usage starts.
            assert!(
                rest[name.len()..width + 3].chars().all(|c| c == ' '),
                "{entry}"
            );
            assert!(!rest[width + 3..].starts_with(' '), "{entry}");
            width + 3
        })
        .collect();
    assert_eq!(usage_columns.len(), 1, "{widened}");
}

#[test]
fn malformed_or_shadowing_flag_additions_are_rejected() {
    let frozen = frozen();
    let serve = &frozen.help["serve"];
    for (parent, name, usage) in [
        ("serve", "listen", "dup"),    // recorded flag
        ("serve", "help", "dup"),      // recorded help
        ("serve", "Bad", "x"),         // not lower case
        ("serve", "-x", "x"),          // leading dash
        ("serve", "", "x"),            // empty
        ("serve", "ok", ""),           // no usage
        ("serve", "ok", "two\nlines"), // control character
        ("", "ok", "x"),               // no recorded command
    ] {
        let addition = flag(parent, name, usage);
        let direct = cli_additions::augment_flags(parent, serve, std::slice::from_ref(&addition));
        let document = format!(
            r#"{{"schema_version":1,"additions":[],"flags":[{}]}}"#,
            serde_json::to_string(&serde_json::json!({"parent":parent,"name":name,"usage":usage}))
                .unwrap()
        );
        let parsed = cli_additions::parse_flags(&document);
        assert!(
            direct.is_err() || parsed.is_err(),
            "{parent}/{name}/{usage:?} must be rejected"
        );
    }
    // A parent that is not a recorded document, and a document without a list.
    let mut help = frozen.help.clone();
    assert!(cli_additions::apply_flags(&mut help, &[flag("no such node", "ok", "x")]).is_err());
    assert!(cli_additions::augment_flags("x", "no flags here\n", &[flag("x", "ok", "x")]).is_err());
    // Declared twice.
    let twice = r#"{"schema_version":1,"additions":[],"flags":[{"parent":"serve","name":"ok","usage":"x"},{"parent":"serve","name":"ok","usage":"y"}]}"#;
    assert!(cli_additions::parse_flags(twice).is_err());
    // Unknown members are refused (typo guard), the empty list is fine.
    assert!(cli_additions::parse_flags(r#"{"schema_version":1,"additions":[],"flags":[{"parent":"serve","name":"ok","usage":"x","kind":"string"}]}"#).is_err());
    assert_eq!(
        cli_additions::parse_flags(r#"{"schema_version":1,"additions":[]}"#),
        Ok(Vec::new())
    );
}
