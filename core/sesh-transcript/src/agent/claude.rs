use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::io::BufRead as _;

use serde_json::Value;

use crate::{block_text, creation_diff, Entry, Ids};

/// Lines Claude writes as the user that the user did not type.
/// "narration" in base64, at each of the three offsets it can start at.
const NARRATION: [&str; 3] = ["bmFycmF0aW9u", "5hcnJhdGlvb", "uYXJyYXRpb2"];
const SIGNATURE_HEAD: usize = 64;

const NOT_TYPED: [&str; 6] = [
    "<local-command-",
    "<bash-",
    "<task-notification>",
    "<system-reminder>",
    "[Request interrupted",
    "Caveat: ",
];

/// One piece of work left running in the background: the call that started it, what to call
/// it, and whether it is a subagent rather than a command.
#[derive(Clone, Debug, PartialEq)]
pub struct Background {
    pub call: String,
    pub label: String,
    pub agent: bool,
}

#[derive(Default)]
pub(super) struct Parser {
    /// A subagent's own Transcript, whose every line is a sidechain of its parent's.
    subagent: bool,
    /// Commands and Agents started in the background and not yet reported finished, by the
    /// call that started them, with what to call them.
    background: Vec<Background>,
    /// The call that started each piece of background work, by the task id that some of its
    /// notifications and TaskStop name instead.
    started: HashMap<String, String>,
    /// What to call each command still in the foreground, in case it is moved to the background.
    commands: HashMap<String, String>,
    /// Whether Claude's last reply ended its turn, so what sesh-mux calls working is only Claude
    /// waiting on its background work.
    turn_over: bool,
    /// The last prompt typed, which Claude writes again wrapped when it is a slash command.
    prompt: Option<String>,
    /// The last prompt typed: the line it follows, its place among the prompts, and its entry.
    typed: Option<(Value, Value, String)>,
    dropped: Vec<String>,
    amended: Vec<String>,
    questions: HashMap<String, String>,
    hidden_results: HashSet<String>,
    tasks: Vec<(String, String)>,
}

impl super::Parse for Parser {
    fn line(&mut self, line: &Value, ids: &mut Ids, out: &mut Vec<Entry>) -> bool {
        self.read(line, ids, out);
        false
    }

    fn fresh(&self) -> Box<dyn super::Parse> {
        Box::new(Self::new(self.subagent))
    }

    fn dropped(&mut self) -> Vec<String> {
        std::mem::take(&mut self.dropped)
    }

    fn amended(&mut self) -> Vec<String> {
        std::mem::take(&mut self.amended)
    }

    fn turn_over(&self) -> bool {
        self.turn_over
    }

    fn background(&self) -> &[Background] {
        &self.background
    }

    /// Only the lines that start or end background work are parsed, so a long Transcript
    /// stays quick.
    fn scan(&mut self, file: File) -> std::io::Result<()> {
        let mut scan = Self::new(self.subagent);
        let mut ids = Ids { tag: String::new(), prefix: String::new(), next: 0 };
        let mut out = Vec::new();
        let mut reader = std::io::BufReader::with_capacity(1 << 20, file);
        let mut line = Vec::new();
        while reader.read_until(b'\n', &mut line)? > 0 {
            let text = std::str::from_utf8(&line).unwrap_or_default();
            if ["run_in_background", "task-notification", "async_launched", "backgroundTaskId", "\"taskId\"", "TaskStop", "Monitor", "\"name\":\"Bash\"", "\"is_error\":true"].iter().any(|word| text.contains(word)) {
                if let Ok(value) = serde_json::from_str::<Value>(text) {
                    scan.read(&value, &mut ids, &mut out);
                    out.clear();
                }
            }
            line.clear();
        }
        self.background = scan.background;
        Ok(())
    }
}

impl Parser {
    pub(super) fn new(subagent: bool) -> Self {
        Self {
            subagent,
            ..Default::default()
        }
    }

    fn read(&mut self, line: &Value, ids: &mut Ids, out: &mut Vec<Entry>) {
        // A subagent is told of its own background work on meta lines.
        if line["type"] == "user" && line["origin"]["kind"] == "task-notification" && (line["isSidechain"] != true || self.subagent) {
            return self.finished(&block_text(&line["message"]["content"]));
        }
        if line["isMeta"] == true && line["type"] == "user" {
            return self.image_source(&block_text(&line["message"]["content"]), out);
        }
        if (line["isSidechain"] == true && !self.subagent)
            || line["isMeta"] == true
            || line["isCompactSummary"] == true
        {
            return;
        }
        let at = &line["timestamp"];
        let content = &line["message"]["content"];
        match line["type"].as_str() {
            // A notice that arrives mid-turn is recorded as queued, never as a user message.
            Some("queue-operation") => self.finished(line["content"].as_str().unwrap_or_default()),
            // A message the user sent while Claude worked, which it read at its next step.
            Some("attachment") if line["attachment"]["type"] == "queued_command" => {
                let queued = &line["attachment"];
                let prompt = block_text(&queued["prompt"]);
                self.finished(&prompt);
                let human = queued["origin"]["kind"]
                    .as_str()
                    .is_none_or(|kind| kind == "human");
                if queued["commandMode"] == "prompt" && human {
                    if let Some(text) = typed_text(&prompt) {
                        out.push(Entry::user(ids.next(), at, text, Vec::new()));
                    }
                }
            }
            Some("user") => {
                if line["origin"]["kind"]
                    .as_str()
                    .is_some_and(|kind| kind != "human")
                {
                    return;
                }
                if let Value::Array(blocks) = content {
                    for block in blocks.iter().filter(|block| block["type"] == "tool_result") {
                        self.result(line, block, ids, out);
                    }
                    if blocks.iter().any(|block| block["type"] == "tool_result") {
                        return;
                    }
                }
                let typed = block_text(content);
                let Some(text) = typed_text(&typed) else { return };
                if typed.contains("<command-name>") && self.prompt.as_ref() == Some(&text) {
                    return;
                }
                self.turn_over = false;
                self.prompt = Some(text.clone());
                let (parent, place) = (&line["parentUuid"], &line["turnPosition"]["promptIndex"]);
                // A turn interrupted before its first reply is dropped, its prompt put back in
                // the input box, and the next prompt takes its place: it follows the same line,
                // or, since Claude 2.1.334, keeps the same number. Messages queued mid-turn are
                // all taken at the next step under one number, and each stays.
                if let Some((before, number, id)) = self.typed.take() {
                    let queued = line["promptSource"] == "queued";
                    let replaces = !queued && ((parent.is_string() && *parent == before) || (place.is_number() && *place == number));
                    if replaces && out.last().is_some_and(|last| last.id == id) {
                        out.pop();
                        self.dropped.push(id);
                    }
                }
                let entry = Entry::user(ids.next(), at, text, Vec::new());
                self.typed = Some((parent.clone(), place.clone(), entry.id.clone()));
                out.push(entry);
            }
            Some("assistant") => {
                match line["message"]["stop_reason"].as_str() {
                    Some("end_turn") => self.turn_over = true,
                    Some(_) => self.turn_over = false,
                    None => {}
                }
                let before = self.background.len();
                for block in content.as_array().into_iter().flatten() {
                    self.assistant_block(block, at, ids, out);
                }
                // A fork's Transcript opens with the call in its parent that started it.
                if self.subagent && line["parentUuid"].is_null() {
                    self.background.truncate(before);
                }
            }
            _ => {}
        }
    }

    fn assistant_block(&mut self, block: &Value, at: &Value, ids: &mut Ids, out: &mut Vec<Entry>) {
        let text = |key: &str| {
            block[key]
                .as_str()
                .map(str::trim)
                .filter(|text| !text.is_empty())
                .map(str::to_string)
        };
        match block["type"].as_str() {
            Some("text") => {
                if let Some(text) = text("text") {
                    out.push(Entry::text_like(ids.next(), "text", at, text));
                }
            }
            Some("thinking") => {
                let kind = if narration(block["signature"].as_str().unwrap_or_default()) {
                    "text"
                } else {
                    "thinking"
                };
                if let Some(text) = text("thinking") {
                    out.push(Entry::text_like(ids.next(), kind, at, text));
                }
            }
            Some("tool_use") => {
                let (Some(call), Some(name)) = (block["id"].as_str(), block["name"].as_str())
                else {
                    return;
                };
                let input = &block["input"];
                if name == "TaskStop" {
                    if let Some(call) = input["task_id"].as_str().and_then(|task| self.started.get(task)) {
                        let call = call.clone();
                        self.background.retain(|work| work.call != call);
                    }
                }
                // Claude writes the flag as a string; older versions wrote a boolean. A Monitor
                // always watches in the background.
                let label = ["description", "command", "prompt"]
                    .iter()
                    .find_map(|key| input[*key].as_str())
                    .unwrap_or(name);
                let label = label.lines().next().unwrap_or_default().to_string();
                if name == "Monitor" || input["run_in_background"] == true || input["run_in_background"] == "true" {
                    self.background.push(Background {
                        call: call.to_string(),
                        label,
                        agent: crate::tool_kind(name) == "task",
                    });
                } else if name == "Bash" {
                    self.commands.insert(call.to_string(), label);
                }
                out.push(match name {
                    "AskUserQuestion" => {
                        let entry = question(&ids.tag, at, input);
                        self.questions.insert(call.to_string(), entry.id.clone());
                        entry
                    }
                    "TodoWrite" | "TaskCreate" | "TaskUpdate" => {
                        self.update_tasks(name, input);
                        self.hidden_results.insert(call.to_string());
                        Entry::todo(ids.next(), at, &self.tasks)
                    }
                    _ => Entry::tool(ids.call(call), at, name, input),
                });
            }
            _ => {}
        }
    }

    /// A `<task-notification>` names the call it reports on; any end status ends it.
    /// Claude replaces an image path the user typed with `[Image #1]`, and names the file
    /// only on a meta line after the message.
    fn image_source(&mut self, text: &str, out: &mut [Entry]) {
        let paths: Vec<&str> = text.lines().filter_map(|line| line.strip_prefix("[Image: source: ")?.strip_suffix(']')).collect();
        let Some(entry) = out.iter_mut().rev().find(|entry| entry.kind == "user") else { return };
        let Some(images) = entry.images.as_mut() else { return };
        let fresh: Vec<String> = paths.into_iter().filter(|path| !images.iter().any(|known| known == path)).map(str::to_string).collect();
        if !fresh.is_empty() {
            images.extend(fresh);
            in_place(images, entry.text.as_deref().unwrap_or_default());
            self.amended.push(entry.id.clone());
        }
    }

    fn finished(&mut self, text: &str) {
        let tag = |name: &str| {
            let start = text.find(&format!("<{name}>"))? + name.len() + 2;
            let end = text[start..].find(&format!("</{name}>"))? + start;
            Some(text[start..end].trim().to_string())
        };
        let task = tag("task-id");
        let call = tag("tool-use-id").or_else(|| self.started.get(task.as_deref()?).cloned());
        // A Monitor that expires says so only in its event.
        let expired = tag("event").is_some_and(|event| event.starts_with("[Monitor expired"));
        let (Some(call), Some(status)) = (call, tag("status").or(expired.then(|| "expired".into()))) else {
            return;
        };
        // A subagent that stops with shells of its own still running reports "completed" early.
        let interim = text.contains("background work of its own still running");
        if status != "running" && !interim {
            self.background.retain(|work| work.call != call);
        }
        // An Agent another subagent started is first heard of here, still working.
        if interim && !self.background.iter().any(|work| work.call == call) {
            let summary = tag("summary").unwrap_or_default();
            let label = summary.split('"').nth(1).unwrap_or("Agent").to_string();
            if let Some(task) = task {
                self.started.insert(task, call.clone());
            }
            self.background.push(Background { call, label, agent: true });
        }
    }

    fn update_tasks(&mut self, name: &str, input: &Value) {
        let field = |value: &Value, key: &str| value[key].as_str().map(str::to_string);
        match name {
            "TodoWrite" => {
                self.tasks = input["todos"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(|todo| Some((field(todo, "content")?, field(todo, "status")?)))
                    .collect();
            }
            "TaskCreate" => {
                if let Some(subject) = field(input, "subject") {
                    self.tasks.push((subject, "pending".into()));
                }
            }
            _ => {
                let Some(index) = input["taskId"]
                    .as_str()
                    .and_then(|id| id.parse::<usize>().ok())
                    .and_then(|id| id.checked_sub(1))
                    .filter(|index| *index < self.tasks.len())
                else {
                    return;
                };
                if let Some(subject) = field(input, "subject") {
                    self.tasks[index].0 = subject;
                }
                if let Some(status) = field(input, "status") {
                    self.tasks[index].1 = status;
                }
            }
        }
    }

    fn result(&mut self, line: &Value, block: &Value, ids: &mut Ids, out: &mut Vec<Entry>) {
        let Some(call) = block["tool_use_id"].as_str() else {
            return;
        };
        let result = &line["toolUseResult"];
        // Work Claude Code refused, such as a Monitor with bad input, never started.
        if block["is_error"] == true {
            self.background.retain(|work| work.call != call);
        }
        // A command moved to the background after it started says so only in its result.
        let command = self.commands.remove(call);
        if let Some(label) = command.filter(|_| result["backgroundTaskId"].is_string()) {
            self.background.push(Background { call: call.to_string(), label, agent: false });
        }
        if self.hidden_results.contains(call) || todo_result(result) {
            return;
        }
        // Claude may run an Agent in the background unasked; only its result says so.
        if let Some(task) = result["agentId"].as_str().or(result["backgroundTaskId"].as_str()).or(result["taskId"].as_str()) {
            self.started.insert(task.to_string(), call.to_string());
        }
        if result["status"] == "async_launched" && !self.background.iter().any(|work| work.call == call) {
            self.background.push(Background {
                call: call.to_string(),
                label: result["description"].as_str().unwrap_or("Agent").to_string(),
                agent: true,
            });
        }
        let at = &line["timestamp"];
        let call_id = match (self.questions.get(call), answers(result)) {
            (Some(id), _) => id.clone(),
            (None, Some(_)) => question(&ids.tag, at, result).id,
            (None, None) => ids.call(call),
        };
        let error = block["is_error"] == true;
        let text = block_text(&block["content"]);
        let mut entry =
            Entry::result(ids.next(), at, call_id, text, error).with_diff(edit_diff(result));
        entry.answers = answers(result);
        out.push(entry);
    }
}

/// Newer models send the prose shown between tool calls as a thinking block whose
/// signature, base64 at its head, names it narration; Claude Code prints it as text.
fn narration(signature: &str) -> bool {
    let head = signature.get(..SIGNATURE_HEAD).unwrap_or(signature);
    NARRATION.iter().any(|word| head.contains(word))
}

/// What TodoWrite, TaskCreate and TaskUpdate return, which shows as their todo entry.
fn todo_result(result: &Value) -> bool {
    !result["newTodos"].is_null()
        || !result["updatedFields"].is_null()
        || result["task"]["subject"].is_string()
}

/// An answered AskUserQuestion's answers, in the order of its questions.
fn answers(result: &Value) -> Option<Vec<String>> {
    let answers = result["answers"].as_object()?;
    let questions = result["questions"].as_array()?;
    Some(
        questions
            .iter()
            .map(|question| {
                question["question"]
                    .as_str()
                    .and_then(|question| answers.get(question)?.as_str())
                    .unwrap_or_default()
                    .to_string()
            })
            .collect(),
    )
}

/// Orders a message's images as they stand in its text: a path where it was written, and a
/// file Claude took where its `[Image #N]` stands, in turn.
fn in_place(images: &mut [String], text: &str) {
    let mut chips = text.match_indices("[Image #").map(|(at, _)| at);
    let mut placed: Vec<(usize, String)> =
        images.iter().map(|path| (text.find(path.as_str()).or_else(|| chips.next()).unwrap_or(usize::MAX), path.clone())).collect();
    placed.sort_by_key(|(at, _)| *at);
    for (image, (_, path)) in images.iter_mut().zip(placed) {
        *image = path;
    }
}

fn typed_text(text: &str) -> Option<String> {
    let text = text.trim();
    if text.is_empty() || NOT_TYPED.iter().any(|prefix| text.starts_with(prefix)) {
        return None;
    }
    if text.contains("<command-name>") {
        let tag = |name: &str| {
            let start = text.find(&format!("<{name}>"))? + name.len() + 2;
            let end = text[start..].find(&format!("</{name}>"))? + start;
            Some(text[start..end].trim().to_string())
        };
        let command = tag("command-name")?;
        return Some(match tag("command-args").filter(|args| !args.is_empty()) {
            Some(args) => format!("{command} {args}"),
            None => command,
        });
    }
    Some(unwrap_pastes(text))
}

/// Claude Code records a paste, which is how Sesh sends a message, between
/// `<pasted_content id="…">` tags; the person typed only what is inside.
pub(crate) fn unwrap_pastes(text: &str) -> String {
    let mut out = String::new();
    let mut rest = text;
    while let Some(start) = rest.find("<pasted_content") {
        out.push_str(&rest[..start]);
        let after = &rest[start..];
        let Some(open) = after.find('>') else { break };
        let close = after.find("</pasted_content").unwrap_or(after.len());
        out.push_str(after[open + 1..close.max(open + 1)].trim_matches('\n'));
        rest = after[close..].find('>').map_or("", |end| &after[close + end + 1..]);
    }
    out.push_str(rest);
    out.trim().to_string()
}

/// Its id comes from the questions, so the copy made from the permission hook
/// before Claude writes it and the copy in the Transcript are one entry.
pub(crate) fn question(tag: &str, at: &Value, input: &Value) -> Entry {
    let questions: Vec<Value> = input["questions"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|question| {
            let options = question["options"].as_array().map(Vec::as_slice).unwrap_or_default();
            let mut out = serde_json::json!({
                "question": question["question"],
                "header": question["header"],
                "multi": question["multiSelect"] == true,
                "options": options
                    .iter()
                    .map(|option| serde_json::json!({
                        "label": option["label"],
                        "description": option["description"],
                    }))
                    .collect::<Vec<_>>(),
            });
            // Only when set, so the ids of questions without previews stay as they were.
            if options.iter().any(|option| option["preview"].is_string()) {
                out["preview"] = true.into();
            }
            out
        })
        .collect();
    let summary = crate::first_line(
        questions
            .first()
            .and_then(|question| question["question"].as_str())
            .unwrap_or("Question"),
    );
    let questions = Value::from(questions);
    let id = format!(
        "{tag}.q{:08x}",
        crate::fnv1a(questions.to_string().as_bytes())
    );
    Entry {
        questions: Some(questions),
        ..Entry::new(id, "question", at, summary)
    }
}

/// Claude's Edit and Write results carry a structured patch of the change.
fn edit_diff(result: &Value) -> Option<String> {
    let file = result["filePath"].as_str()?;
    let hunks = result["structuredPatch"]
        .as_array()
        .filter(|hunks| !hunks.is_empty());
    let Some(hunks) = hunks else {
        return (result["type"] == "create")
            .then(|| creation_diff(file, result["content"].as_str().unwrap_or_default()));
    };
    let mut diff = format!("--- {file}\n+++ {file}\n");
    for hunk in hunks {
        diff.push_str(&format!(
            "@@ -{},{} +{},{} @@\n",
            hunk["oldStart"], hunk["oldLines"], hunk["newStart"], hunk["newLines"]
        ));
        for line in hunk["lines"].as_array().into_iter().flatten() {
            diff.push_str(line.as_str().unwrap_or_default());
            diff.push('\n');
        }
    }
    Some(diff)
}
