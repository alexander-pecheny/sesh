//! Replays a recording through the same Machine the follower runs, on the recording's own
//! clock, and reports the Session log it ends with and what a device watching it saw at each
//! tick: any message shown twice, any item that moved. A recording's `act` is a device's request,
//! such as a message sent, which the replay takes as the follower would and plays nowhere.

use std::cell::RefCell;
use std::collections::HashMap;
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::sync::{mpsc, Arc};
use std::time::{Duration, Instant};

use serde_json::{json, Value};

use crate::follower::{Input, Source};
use crate::log::Log;
use crate::serve::{Machine, Shared};

type Result<T> = std::result::Result<T, String>;

/// sesh-mux as recorded: each pane's screen as it last was at the replay's time.
struct Recorded {
    screens: HashMap<(String, bool), Vec<(u64, String)>>,
    now: Rc<RefCell<u64>>,
}

impl Source for Recorded {
    fn panes(&mut self) -> Result<Vec<Value>> {
        Ok(Vec::new())
    }

    fn read(&mut self, pane_id: &str, ansi: bool) -> Result<String> {
        let now = *self.now.borrow();
        self.screens
            .get(&(pane_id.to_string(), ansi))
            .and_then(|screens| screens.iter().rev().find(|(at, _)| *at <= now))
            .map(|(_, screen)| screen.clone())
            .ok_or_else(|| "no screen recorded yet".to_string())
    }

    fn input(&mut self, _: &str, _: &Input) -> Result<()> {
        Err("a replay takes no input".into())
    }
}

/// sesh-mux's hands in a replay, which play nothing.
struct Idle;

impl Source for Idle {
    fn panes(&mut self) -> Result<Vec<Value>> {
        Ok(Vec::new())
    }

    fn read(&mut self, _: &str, _: bool) -> Result<String> {
        Err("a replay plays no acts".into())
    }

    fn input(&mut self, _: &str, _: &Input) -> Result<()> {
        Ok(())
    }
}

pub struct Outcome {
    /// Each session's items at the end, in order, as `kind: text`.
    pub items: HashMap<String, Vec<String>>,
    /// Every moment a device showed a message twice at once.
    pub doubles: Vec<String>,
    /// Every item a device saw change its place after it landed.
    pub moves: Vec<String>,
    /// The `item` lines a device watching every session was sent, tick by tick.
    pub ticks: Vec<Tick>,
    /// How many items were ever shown from the screen before the Transcript had them.
    pub provisional: usize,
    /// What a device watching every session from the start was sent, as `attach` prints it.
    pub lines: Vec<Value>,
}

pub struct Tick {
    /// The recording's time, in milliseconds.
    pub at: u64,
    pub items: Vec<Value>,
}

pub fn replay(recording: &Path, work: &Path) -> Result<Outcome> {
    let text = std::fs::read_to_string(recording).map_err(|err| format!("{}: {err}", recording.display()))?;
    let events: Vec<Value> = text.lines().filter_map(|line| serde_json::from_str(line).ok()).collect();
    std::fs::create_dir_all(work).map_err(|err| err.to_string())?;
    let mut screens: HashMap<(String, bool), Vec<(u64, String)>> = HashMap::new();
    for event in &events {
        if let (Some(pane), Some(screen)) = (event["read"].as_str(), event["screen"].as_str()) {
            let key = (pane.to_string(), event["ansi"].as_bool().unwrap_or(false));
            screens.entry(key).or_default().push((event["at"].as_u64().unwrap_or(0), screen.to_string()));
        }
    }
    let now = Rc::new(RefCell::new(0u64));
    let source: Rc<RefCell<dyn Source>> = Rc::new(RefCell::new(Recorded { screens, now: now.clone() }));
    let db = work.join("sessions.db");
    let _ = std::fs::remove_file(&db);
    let mut machine = Machine::new(Log::open(&db)?, Shared(source)).with_hands(Arc::new(|| Box::new(Idle)));
    let mut moved: HashMap<String, PathBuf> = HashMap::new();
    let start = Instant::now();
    let mut doubles = Vec::new();
    let mut moves = Vec::new();
    let mut ticks = Vec::new();
    let mut device = Device::default();
    let mut provisional = std::collections::HashSet::new();
    let mut lines = vec![json!({"t": "hello", "protocol": crate::serve::PROTOCOL, "version": crate::version()})];
    let mut watched: HashMap<String, i64> = HashMap::new();
    let mut summaries = 0;
    let mut last: Vec<Value> = Vec::new();
    for event in &events {
        let at = event["at"].as_u64().unwrap_or(0);
        *now.borrow_mut() = at;
        if let (Some(path), Some(lines)) = (event["transcript"].as_str(), event["lines"].as_str()) {
            let local = local(&mut moved, work, path);
            let mut file = std::fs::OpenOptions::new().create(true).append(true).open(&local).map_err(|err| err.to_string())?;
            file.write_all(lines.as_bytes()).map_err(|err| err.to_string())?;
        }
        // A follower that stops and starts again resumes from the cursor the log keeps.
        if event["restart"] == true {
            machine = Machine::new(Log::open(&db)?, machine.source()).with_hands(Arc::new(|| Box::new(Idle)));
            continue;
        }
        if let Some(panes) = event["panes"].as_array() {
            last = panes.iter().map(|pane| relocate(pane, &mut moved, work)).collect();
            machine.tick(&last, start + Duration::from_millis(at))?;
        } else if let Some(request) = event.get("act") {
            machine.act(request["session"].as_str().unwrap_or_default(), request.clone(), mpsc::channel().0);
        } else {
            continue;
        }
        let panes = &last;
        let sent = lines.len();
        watch(&machine.log, panes, &mut watched, &mut summaries, &mut lines)?;
        let items: Vec<Value> = lines[sent..].iter().filter(|line| line["t"] == "item").cloned().collect();
        device.see(&items, at, &mut moves, &mut doubles);
        ticks.push(Tick { at, items });
        for pane in panes {
            let session = pane["pane_id"].as_str().unwrap_or_default();
            for item in machine.log.last(session, usize::MAX)? {
                if item["final"] == false {
                    provisional.insert(item["id"].to_string());
                }
            }
        }
    }
    let panes: Vec<Value> = events.iter().filter_map(|event| event["panes"].as_array()).flatten().cloned().collect();
    Ok(Outcome { items: shown(&machine.log, &panes)?.into_iter().collect(), doubles, moves, ticks, provisional: provisional.len(), lines })
}

/// The rows a device holds, by session and id.
#[derive(Default)]
struct Device(HashMap<(String, String), Value>);

impl Device {
    /// Takes in one tick's rows, noting any that moved and any message then shown twice.
    fn see(&mut self, items: &[Value], at: u64, moves: &mut Vec<String>, doubles: &mut Vec<String>) {
        for item in items {
            let key = (item["session"].as_str().unwrap_or_default().to_string(), item["id"].as_str().unwrap_or_default().to_string());
            // A message has no place until the Agent takes it.
            let placed = |held: &&Value| !matches!(held["entry"]["state"].as_str(), Some("queued" | "handed" | "sent" | "lost"));
            if let Some(held) = self.0.get(&key).filter(|held| held["ord"] != item["ord"]).filter(placed) {
                moves.push(format!("{} at {at} ms: {} from {} to {}", key.0, key.1, held["ord"], item["ord"]));
            }
            self.0.insert(key, item.clone());
        }
        let mut seen = std::collections::HashSet::new();
        for item in self.0.values().filter(|item| item["gone"] == false) {
            let (session, entry) = (item["session"].as_str().unwrap_or_default(), &item["entry"]);
            let kind = entry["kind"].as_str().unwrap_or_default();
            let text = format!("{kind}: {}", entry["text"].as_str().unwrap_or_default().trim());
            if matches!(kind, "user" | "text") && !seen.insert((session, text.clone())) {
                doubles.push(format!("{session} at {at} ms: {text}"));
            }
        }
    }
}

/// What `serve` sends a device that watches each pane from its first tick on.
fn watch(log: &Log, panes: &[Value], watched: &mut HashMap<String, i64>, summaries: &mut i64, lines: &mut Vec<Value>) -> Result<()> {
    for pane in panes {
        let session = pane["pane_id"].as_str().unwrap_or_default();
        if !watched.contains_key(session) {
            let head = log.head()?;
            lines.extend(log.last(session, usize::MAX)?);
            lines.push(json!({"t": "opened", "session": session, "seq": head}));
            watched.insert(session.to_string(), head);
        }
    }
    for line in log.sessions_since(*summaries)? {
        *summaries = line["seq"].as_i64().unwrap_or(*summaries);
        lines.push(line);
    }
    for (session, seen) in watched.iter_mut() {
        for line in log.items_since(session, *seen)? {
            *seen = line["seq"].as_i64().unwrap_or(*seen);
            lines.push(line);
        }
    }
    Ok(())
}

/// Each session's items as `kind: text`, in order.
fn shown(log: &Log, panes: &[Value]) -> Result<Vec<(String, Vec<String>)>> {
    let mut sessions: Vec<String> = panes.iter().filter_map(|pane| pane["pane_id"].as_str().map(str::to_string)).collect();
    sessions.sort();
    sessions.dedup();
    sessions
        .into_iter()
        .map(|session| {
            let items = log.last(&session, usize::MAX)?;
            let texts = items
                .iter()
                .map(|item| {
                    let entry = &item["entry"];
                    let text = entry["text"].as_str().or(entry["command"].as_str()).or(entry["summary"].as_str()).unwrap_or_default();
                    format!("{}: {}", entry["kind"].as_str().unwrap_or("item"), text.trim())
                })
                .collect();
            Ok((session, texts))
        })
        .collect()
}

fn local(moved: &mut HashMap<String, PathBuf>, work: &Path, path: &str) -> PathBuf {
    let count = moved.len();
    moved
        .entry(path.to_string())
        .or_insert_with(|| {
            let folder = work.join(format!("t{count}"));
            let _ = std::fs::create_dir_all(&folder);
            folder.join(Path::new(path).file_name().unwrap_or_default())
        })
        .clone()
}

/// The pane as recorded, its Transcript moved into the replay's folder.
fn relocate(pane: &Value, moved: &mut HashMap<String, PathBuf>, work: &Path) -> Value {
    let mut pane = pane.clone();
    let session = &pane["agent_session"];
    let path = session["path"].as_str().or((session["kind"] == "path").then(|| session["value"].as_str()).flatten());
    if let Some(path) = path.map(str::to_string) {
        let local = local(moved, work, &path).to_string_lossy().into_owned();
        // By path, not id, so a Transcript not written yet is never looked for under $HOME.
        pane["agent_session"]["path"] = local.clone().into();
        (pane["agent_session"]["kind"], pane["agent_session"]["value"]) = ("path".into(), local.into());
    }
    pane
}

/// `sesh-transcript replay FILE`: the items each session ends with, then any doubles and
/// moves; with `--lines`, what a device watching it was sent instead.
pub fn print(recording: &Path, sent: bool) -> Result<i32> {
    let work = std::env::temp_dir().join(format!("sesh-replay-{}", std::process::id()));
    let outcome = replay(recording, &work)?;
    let _ = std::fs::remove_dir_all(&work);
    if sent {
        outcome.lines.iter().for_each(|line| println!("{line}"));
        return Ok(0);
    }
    let mut sessions: Vec<_> = outcome.items.into_iter().collect();
    sessions.sort();
    for (session, items) in sessions {
        println!("{}", json!({"session": session, "items": items}));
    }
    println!("{}", json!({"provisional": outcome.provisional}));
    for double in &outcome.doubles {
        println!("{}", json!({"double": double}));
    }
    for moved in &outcome.moves {
        println!("{}", json!({"moved": moved}));
    }
    Ok(if outcome.doubles.is_empty() && outcome.moves.is_empty() { 0 } else { 1 })
}
