//! Commands that did not exist in the Go oracle (docs/rust-port/cli-additions.md).
//!
//! The recorded Cobra documents (`testdata/port/cli/cobra-help.json`) are
//! history and never change. New commands are declared in
//! `assets/cli-additions.json`; this module inserts one list line per
//! declaration into the recorded document of the parent node, with Cobra's own
//! rules (alphabetical within the group, name column `max(11, longest)` wide).
//! It is std + serde only because the integration tests include this file.
use std::collections::BTreeMap;

use serde::Deserialize;

/// Cobra's `minNamePadding`.
const MIN_NAME_PADDING: usize = 11;

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Addition {
    /// Help key of the frozen parent node: `""` is the root, `meeting` is `symdesk meeting`.
    pub parent: String,
    pub name: String,
    /// Heading of the command list in the parent's document, without the colon.
    pub group: String,
    pub short: String,
    pub help: Help,
    /// Create this command group when the recorded document has no such
    /// heading. Used only by the `symaira` additions layer; a missing heading
    /// remains an error for every ordinary addition.
    #[serde(default)]
    pub new_group: bool,
}

/// How `symdesk help <path>` answers for the added command.
#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
#[serde(tag = "source", rename_all = "lowercase", deny_unknown_fields)]
pub enum Help {
    /// The linked-in journal's own usage (`symroom [words] --help`); root `room` only.
    Symroom,
    /// The document itself.
    Text { text: String },
}

/// A flag the Go oracle never had, added to a recorded command (`serve --memory`).
///
/// Only a plain boolean switch is supported. The recorded document of `parent`
/// gains one line in its `Flags:` list; the flag is parsed like any other of
/// that command but is hidden from `__complete` (completion stays frozen, as for
/// added commands).
#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct FlagAddition {
    /// Help key of the recorded command: `serve` is `symdesk serve`.
    pub parent: String,
    /// Long name without the dashes.
    pub name: String,
    /// One line of help, as Cobra prints it after the name column.
    pub usage: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct File {
    schema_version: u32,
    additions: Vec<Addition>,
    /// Additions shown only by the unified `symaira` binary. The legacy
    /// `symdesk` test binary keeps the frozen + base-additions bytes.
    #[serde(default)]
    symaira: Vec<Addition>,
    #[serde(default)]
    flags: Vec<FlagAddition>,
}

impl Addition {
    fn check(&self) -> Result<(), String> {
        let name = &self.name;
        if name.is_empty()
            || name.starts_with('-')
            || name.starts_with("__")
            || name.chars().any(|c| c.is_whitespace() || c.is_control())
        {
            return Err(format!("invalid command name {name:?}"));
        }
        if self.short.is_empty() || self.short.chars().any(char::is_control) {
            return Err(format!("{name}: short must be one non-empty line"));
        }
        if !self.group.ends_with("Commands") {
            return Err(format!(
                "{name}: group {:?} is not a command list",
                self.group
            ));
        }
        match &self.help {
            Help::Symroom if self.parent.is_empty() && name == "room" => Ok(()),
            Help::Symroom => Err(format!(
                "{name}: the symroom help source is for the root `room` only"
            )),
            Help::Text { text } if text.ends_with('\n') => Ok(()),
            Help::Text { .. } => Err(format!("{name}: help text must end with a newline")),
        }
    }
}

impl FlagAddition {
    fn check(&self) -> Result<(), String> {
        let name = &self.name;
        if name.is_empty()
            || name.starts_with('-')
            || !name
                .chars()
                .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-')
        {
            return Err(format!("invalid flag name {name:?}"));
        }
        if self.parent.is_empty() {
            return Err(format!("--{name}: a flag needs a recorded command"));
        }
        if self.usage.is_empty() || self.usage.chars().any(char::is_control) {
            return Err(format!("--{name}: usage must be one non-empty line"));
        }
        Ok(())
    }
}

fn parse_file(json: &str) -> Result<File, String> {
    let file: File = serde_json::from_str(json).map_err(|error| error.to_string())?;
    if file.schema_version != 1 {
        return Err(format!(
            "unsupported schema_version {}",
            file.schema_version
        ));
    }
    for (index, addition) in file.additions.iter().chain(file.symaira.iter()).enumerate() {
        addition.check()?;
        let all: Vec<&Addition> = file.additions.iter().chain(file.symaira.iter()).collect();
        if all[..index]
            .iter()
            .any(|other| other.parent == addition.parent && other.name == addition.name)
        {
            return Err(format!("{}: declared twice", addition.name));
        }
    }
    for (index, flag) in file.flags.iter().enumerate() {
        flag.check()?;
        if file.flags[..index]
            .iter()
            .any(|other| other.parent == flag.parent && other.name == flag.name)
        {
            return Err(format!("--{}: declared twice", flag.name));
        }
    }
    Ok(file)
}

pub fn parse(json: &str) -> Result<Vec<Addition>, String> {
    parse_file(json).map(|file| file.additions)
}

/// The additions shown only by the unified binary, from the same reviewed file.
pub fn parse_symaira(json: &str) -> Result<Vec<Addition>, String> {
    parse_file(json).map(|file| file.symaira)
}

/// The declared flag additions of a document in the format of
/// `assets/cli-additions.json`.
pub fn parse_flags(json: &str) -> Result<Vec<FlagAddition>, String> {
    parse_file(json).map(|file| file.flags)
}

/// The flag additions this product declares, validated on first use.
pub fn declared_flags() -> &'static [FlagAddition] {
    static DECLARED: std::sync::OnceLock<Vec<FlagAddition>> = std::sync::OnceLock::new();
    DECLARED.get_or_init(|| {
        parse_flags(include_str!("../assets/cli-additions.json"))
            .expect("assets/cli-additions.json")
    })
}

/// The additions this product declares, validated on first use.
pub fn declared() -> &'static [Addition] {
    static DECLARED: std::sync::OnceLock<Vec<Addition>> = std::sync::OnceLock::new();
    DECLARED.get_or_init(|| {
        parse(include_str!("../assets/cli-additions.json")).expect("assets/cli-additions.json")
    })
}

/// Additions declared for the unified binary only.
pub fn declared_symaira() -> &'static [Addition] {
    static DECLARED: std::sync::OnceLock<Vec<Addition>> = std::sync::OnceLock::new();
    DECLARED.get_or_init(|| {
        parse_symaira(include_str!("../assets/cli-additions.json"))
            .expect("assets/cli-additions.json")
    })
}

/// The additions in force for a displayed program name. The legacy binary
/// keeps the reviewed base list byte for byte; `symaira` adds its own layer.
pub fn effective_for(symaira: bool) -> &'static [Addition] {
    static BASE: std::sync::OnceLock<Vec<Addition>> = std::sync::OnceLock::new();
    static UNIFIED: std::sync::OnceLock<Vec<Addition>> = std::sync::OnceLock::new();
    let cache = if symaira { &UNIFIED } else { &BASE };
    cache.get_or_init(|| {
        let mut all = declared().to_vec();
        if symaira {
            all.extend_from_slice(declared_symaira());
        }
        all
    })
}

/// A list entry of a Cobra command list: `  <name padded> <short>`.
struct Entry<'a> {
    name: &'a str,
    short: &'a str,
}

fn is_list_heading(line: &str) -> bool {
    !line.starts_with(' ') && line.ends_with("Commands:")
}

fn parse_entry(line: &str) -> Result<(Entry<'_>, usize), String> {
    let rest = line
        .strip_prefix("  ")
        .ok_or_else(|| format!("not a command list entry: {line:?}"))?;
    let name_end = rest
        .find(' ')
        .ok_or_else(|| format!("entry without description: {line:?}"))?;
    let (name, tail) = rest.split_at(name_end);
    let short = tail.trim_start_matches(' ');
    if short.is_empty() {
        return Err(format!("entry without description: {line:?}"));
    }
    // Cobra: rpad(name, padding) + " " + short.
    let padding = name.len() + (tail.len() - short.len()) - 1;
    Ok((Entry { name, short }, padding))
}

/// `doc` of the node `key` with every addition declared for that node inserted.
pub fn augment(key: &str, doc: &str, additions: &[Addition]) -> Result<String, String> {
    let mut text = doc.to_owned();
    for addition in additions.iter().filter(|a| a.parent == key) {
        text = insert(&text, addition)?;
    }
    Ok(text)
}

fn insert(doc: &str, addition: &Addition) -> Result<String, String> {
    let mut lines: Vec<String> = doc.split('\n').map(str::to_owned).collect();
    let heading = format!("{}:", addition.group);
    // (heading index, entry range) of every command list.
    let mut lists: Vec<(usize, std::ops::Range<usize>)> = Vec::new();
    let mut index = 0;
    while index < lines.len() {
        if is_list_heading(&lines[index]) {
            let start = index + 1;
            let mut end = start;
            while end < lines.len() && !lines[end].is_empty() {
                end += 1;
            }
            lists.push((index, start..end));
            index = end;
        } else {
            index += 1;
        }
    }
    let mut padding: Option<usize> = None;
    for (_, range) in &lists {
        for line in &lines[range.clone()] {
            let (entry, own) = parse_entry(line)?;
            if *padding.get_or_insert(own) != own {
                return Err(format!("inconsistent name padding at {line:?}"));
            }
            if entry.name == addition.name {
                return Err(format!(
                    "{}: already a command of this document",
                    addition.name
                ));
            }
        }
    }
    let padding = padding.ok_or_else(|| "document has no command list".to_owned())?;
    let target = match lists.iter().find(|(at, _)| lines[*at] == heading) {
        Some((_, range)) => range.clone(),
        None if addition.new_group => {
            // A new group belongs before Cobra's generated commands; `flags`
            // additions are applied after command additions.
            let at = lines
                .iter()
                .position(|line| line == "Additional Commands:")
                .or_else(|| lines.iter().position(|line| line == "Flags:"))
                .unwrap_or(lines.len());
            lines.splice(at..at, [heading.clone(), String::new()]);
            at + 1..at + 1
        }
        None => {
            return Err(format!(
                "{}: no `{heading}` list in this document",
                addition.name
            ));
        }
    };
    let mut position = target.end;
    for at in target.clone() {
        if parse_entry(&lines[at])?.0.name > addition.name.as_str() {
            position = at;
            break;
        }
    }
    let widened = padding.max(addition.name.len()).max(MIN_NAME_PADDING);
    if widened != padding {
        for (_, range) in &lists {
            for line in &mut lines[range.clone()] {
                let (entry, _) = parse_entry(line)?;
                *line = format!("  {:<widened$} {}", entry.name, entry.short);
            }
        }
    }
    lines.insert(
        position,
        format!("  {:<widened$} {}", addition.name, addition.short),
    );
    Ok(lines.join("\n"))
}

/// Apply the additions to the recorded documents; every `parent` must be a
/// recorded help key.
pub fn apply(
    help: &mut BTreeMap<String, String>,
    root_usage: &mut String,
    additions: &[Addition],
) -> Result<(), String> {
    for addition in additions {
        // A recorded node, or the command path of another addition (`meeting
        // speaker` for `meeting speaker label`): only recorded nodes get a list
        // line inserted, an added group carries its own list in its text.
        let under_addition = additions
            .iter()
            .any(|other| path_of(other) == addition.parent);
        if !help.contains_key(&addition.parent) && !under_addition {
            return Err(format!(
                "{}: parent {:?} is not a recorded command",
                addition.name, addition.parent
            ));
        }
    }
    for (key, doc) in help.iter_mut() {
        *doc = augment(key, doc, additions)?;
    }
    *root_usage = augment("", root_usage, additions)?;
    Ok(())
}

/// `parent` words + `name`: the command path of an addition (`meeting speaker label`).
fn path_of(addition: &Addition) -> String {
    if addition.parent.is_empty() {
        addition.name.clone()
    } else {
        format!("{} {}", addition.parent, addition.name)
    }
}

/// The addition whose command path (`parent` words + `name`) is a prefix of
/// `topics`, with the number of words it consumed. The longest path wins, so
/// `meeting speaker label` is not answered by the `meeting speaker` group.
pub fn find_help<'a>(
    additions: &'a [Addition],
    topics: &[String],
) -> Option<(&'a Addition, usize)> {
    additions
        .iter()
        .filter_map(|addition| {
            let path = path_of(addition);
            let words: Vec<&str> = path.split(' ').collect();
            let matches = topics.len() >= words.len()
                && words.iter().zip(topics).all(|(want, got)| want == got);
            matches.then_some((addition, words.len()))
        })
        .max_by_key(|(_, consumed)| *consumed)
}

/// One line of a Cobra `Flags:` list: `  -h, --help   usage`.
struct FlagLine<'a> {
    /// `-h, ` or four spaces (the shorthand column).
    shorthand: &'a str,
    /// `--name` or `--name string`.
    name: &'a str,
    usage: &'a str,
}

fn flag_long_name(entry: &str) -> &str {
    entry
        .strip_prefix("--")
        .and_then(|rest| rest.split(' ').next())
        .unwrap_or(entry)
}

fn parse_flag_line(line: &str) -> Result<FlagLine<'_>, String> {
    let rest = line
        .strip_prefix("  ")
        .filter(|rest| rest.is_char_boundary(4))
        .ok_or_else(|| format!("not a flag list entry: {line:?}"))?;
    let (shorthand, rest) = rest.split_at(4);
    let well_formed = shorthand == "    "
        || (shorthand.starts_with('-')
            && shorthand.ends_with(", ")
            && shorthand.len() == 4
            && rest.starts_with("--"));
    if !well_formed || !rest.starts_with("--") {
        return Err(format!("not a flag list entry: {line:?}"));
    }
    // The name column is padded with at least three spaces before the usage.
    let split = rest
        .find("   ")
        .ok_or_else(|| format!("flag entry without description: {line:?}"))?;
    let (name, tail) = rest.split_at(split);
    let usage = tail.trim_start_matches(' ');
    if usage.is_empty() {
        return Err(format!("flag entry without description: {line:?}"));
    }
    Ok(FlagLine {
        shorthand,
        name,
        usage,
    })
}

/// `doc` of the node `key` with every flag addition declared for that node
/// inserted into its `Flags:` list: sorted by long name, the name column
/// `max(longest)` wide plus three spaces (Cobra's own layout).
pub fn augment_flags(key: &str, doc: &str, flags: &[FlagAddition]) -> Result<String, String> {
    let mut text = doc.to_owned();
    for flag in flags.iter().filter(|flag| flag.parent == key) {
        text = insert_flag(&text, flag)?;
    }
    Ok(text)
}

fn insert_flag(doc: &str, flag: &FlagAddition) -> Result<String, String> {
    let mut lines: Vec<String> = doc.split('\n').map(str::to_owned).collect();
    let heading = lines
        .iter()
        .position(|line| line == "Flags:")
        .ok_or_else(|| format!("--{}: no `Flags:` list in this document", flag.name))?;
    let start = heading + 1;
    let mut end = start;
    while end < lines.len() && !lines[end].is_empty() {
        end += 1;
    }
    let mut entries: Vec<(String, String, String)> = Vec::new();
    for line in &lines[start..end] {
        let parsed = parse_flag_line(line)?;
        if flag_long_name(parsed.name) == flag.name {
            return Err(format!("--{}: already a flag of this document", flag.name));
        }
        entries.push((
            parsed.shorthand.to_owned(),
            parsed.name.to_owned(),
            parsed.usage.to_owned(),
        ));
    }
    let new_name = format!("--{}", flag.name);
    let position = entries
        .iter()
        .position(|(_, name, _)| flag_long_name(name) > flag.name.as_str())
        .unwrap_or(entries.len());
    entries.insert(position, ("    ".to_owned(), new_name, flag.usage.clone()));
    let width = entries
        .iter()
        .map(|(_, name, _)| name.len())
        .max()
        .unwrap_or(0);
    let rendered: Vec<String> = entries
        .iter()
        .map(|(shorthand, name, usage)| format!("  {shorthand}{name:<width$}   {usage}"))
        .collect();
    lines.splice(start..end, rendered);
    Ok(lines.join("\n"))
}

/// Apply the flag additions to the recorded documents; every `parent` must be
/// a recorded help key.
pub fn apply_flags(
    help: &mut BTreeMap<String, String>,
    flags: &[FlagAddition],
) -> Result<(), String> {
    for flag in flags {
        if !help.contains_key(&flag.parent) {
            return Err(format!(
                "--{}: parent {:?} is not a recorded command",
                flag.name, flag.parent
            ));
        }
    }
    for (key, doc) in help.iter_mut() {
        *doc = augment_flags(key, doc, flags)?;
    }
    Ok(())
}
