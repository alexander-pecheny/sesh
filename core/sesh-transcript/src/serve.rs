//! The follower (ADR 0011): one process per machine that follows every Agent sesh-mux runs
//! there into the Session log, and serves devices over a local socket (ADR 0012).

use std::cell::RefCell;
use std::collections::{HashMap, VecDeque};
use std::fs::{File, OpenOptions};
use std::io::{BufRead as _, BufReader, ErrorKind, Read as _, Write as _};
use std::os::fd::AsRawFd as _;
use std::os::unix::net::{UnixListener, UnixStream};
use std::os::unix::process::CommandExt as _;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::rc::Rc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{mpsc, Arc};
use std::time::{Duration, Instant};

use serde_json::{json, Value};

use crate::agent::{transcript_path, Agent};
use crate::follower::{slim, Event, Follower, Mux, Input, Source};
use crate::log::{Log, Writer};
use crate::reconcile::{Change, HANDED, LOST, QUEUED, SENT};
use crate::{Entry, Transcript};

pub const PROTOCOL: u64 = 5;
const TICK: Duration = Duration::from_millis(100);
/// sesh-mux's panes are listed less often than the screens of working Agents are read.
const LIST_EVERY: u32 = 2;
const GONE_AFTER: Duration = Duration::from_secs(2);
/// How long sesh-mux may fail to list its panes, as while it restarts, before its Agents count as gone.
const MUX_GONE_AFTER: Duration = Duration::from_secs(30);
/// With no device attached this long, the follower leaves; the Transcript fills the gap later.
const IDLE_EXIT: Duration = Duration::from_secs(6 * 60 * 60);
const PING: Duration = Duration::from_secs(30);
/// Entries a session starts with when the follower first meets it.
const FIRST: usize = 200;
/// Items a device gets when it opens a session.
const OPENING: usize = 80;
/// The newest of them, sent ahead of the rest for the device to show at once.
const LATEST: usize = 10;
/// The older ones a device takes at a time when it catches up on many sessions in turn.
const BATCH: usize = 20;
const START_WAIT: Duration = Duration::from_secs(3);
/// How long a follower asked to leave gives the acts it took to be played and answered.
const LEAVE_WAIT: Duration = Duration::from_secs(5);
/// How many requests a follower remembers taking, so one asked again is not played twice.
const TAKEN: usize = 64;

type Result<T> = std::result::Result<T, String>;

fn ended() -> [Event; 2] {
    [Event::State("ended".into()), Event::Live(Default::default())]
}

/// The follower's protocol and its Session log's schema, as in `p4-s1`, which name its folder:
/// every helper build that shares both runs the same follower (ADR 0014).
pub fn follower() -> String {
    format!("p{PROTOCOL}-s{}", crate::log::VERSION)
}

/// Orders the builds of one follower, so a newer one takes over: build-helpers.sh stamps its
/// UTC time and a dev build is 0. SESH_BUILD at run time stands in, so a test can play either.
fn build() -> u64 {
    let stamp = std::env::var("SESH_BUILD").ok().or(option_env!("SESH_BUILD").map(str::to_string));
    stamp.and_then(|stamp| stamp.parse().ok()).unwrap_or(0)
}

fn home() -> PathBuf {
    std::env::var_os("HOME").map(PathBuf::from).unwrap_or_default().join(".sesh/follower").join(follower())
}

fn socket() -> PathBuf {
    home().join("follower.sock")
}

// MARK: the machine

/// A shared Source, so every follower and the pane list go through one recorder.
#[derive(Clone)]
pub struct Shared(pub Rc<RefCell<dyn Source>>);

impl Source for Shared {
    fn panes(&mut self) -> Result<Vec<Value>> {
        self.0.borrow_mut().panes()
    }

    fn read(&mut self, pane_id: &str, ansi: bool) -> Result<String> {
        self.0.borrow_mut().read(pane_id, ansi)
    }

    fn input(&mut self, pane_id: &str, input: &Input) -> Result<()> {
        self.0.borrow_mut().input(pane_id, input)
    }

    fn call(&mut self, method: &str, params: Value) -> std::result::Result<Value, Value> {
        self.0.borrow_mut().call(method, params)
    }
}

/// Makes the Source an act plays through on a thread of its own.
pub type Hands = Arc<dyn Fn() -> Box<dyn Source + Send> + Send + Sync>;
/// One act for a pane's thread: the request, the pane as last listed, and where its reply goes.
type Job = (Value, Option<Value>, mpsc::Sender<Value>);
/// An act that failed: its session and its request.
type Failed = (String, Value);

struct Followed {
    follower: Follower,
    writer: Writer,
    seen: Instant,
    /// Whether the Agent was working at the last tick, so the end of its turn is seen.
    working: bool,
    auditing: bool,
}

/// A session whose whole Transcript is to be read against its log, and what reading it found.
type Audit = (String, Agent, PathBuf);
type Audited = (String, PathBuf, Option<Vec<Entry>>);

/// Reads Transcripts whole on a thread of its own, one at a time, so the follower's loop never
/// waits on a long one and a new helper checking every session takes one core at most.
fn auditor() -> (mpsc::Sender<Audit>, mpsc::Receiver<Audited>) {
    let (ask, jobs) = mpsc::channel::<Audit>();
    let (done, results) = mpsc::channel();
    std::thread::spawn(move || {
        for (key, agent, path) in jobs {
            let mut transcript = Transcript::new(agent, &path);
            let entries = transcript.read(None).ok().map(|_| {
                slim(&mut transcript.entries);
                transcript.entries
            });
            if done.send((key, path, entries)).is_err() {
                return;
            }
        }
    });
    (ask, results)
}

/// What the follower does each tick, apart from sockets, so a recording can drive it too.
pub struct Machine {
    pub log: Log,
    source: Shared,
    sessions: HashMap<String, Followed>,
    /// The panes as sesh-mux last listed them, which answers and permissions are checked against.
    panes: Vec<Value>,
    hands: Hands,
    /// Each pane's queue of acts, played in order on the pane's own thread.
    acts: HashMap<String, mpsc::Sender<Job>>,
    /// How many acts are taken and not yet answered.
    playing: Arc<AtomicUsize>,
    /// When a newer build asked this follower to leave, after which it takes no more acts.
    leaving: Option<Instant>,
    /// Acts that failed, for the message each carried to be dropped or marked lost.
    failed: (mpsc::Sender<Failed>, mpsc::Receiver<Failed>),
    /// The time of the last tick: the clock, or a recording's.
    now: Instant,
    /// The ids of the requests taken lately, which a device that heard no answer asks again.
    taken: VecDeque<String>,
    /// When this follower first listed the panes, until it has ended the sessions an earlier
    /// follower left as running.
    first: Option<Instant>,
    audits: (mpsc::Sender<Audit>, mpsc::Receiver<Audited>),
}

impl Machine {
    pub fn new(log: Log, source: Shared) -> Self {
        let (hands, failed): (Hands, _) = (Arc::new(|| Box::new(Mux)), mpsc::channel());
        Machine { log, source, sessions: HashMap::new(), panes: Vec::new(), hands, acts: HashMap::new(), playing: Arc::default(), leaving: None, failed, now: Instant::now(), taken: VecDeque::new(), first: Some(Instant::now()), audits: auditor() }
    }

    pub fn with_hands(self, hands: Hands) -> Self {
        Machine { hands, ..self }
    }

    pub fn source(&self) -> Shared {
        self.source.clone()
    }

    pub fn following(&self) -> usize {
        self.sessions.len()
    }

    /// One look at every pane: new Agents are met, known ones followed, gone ones ended.
    pub fn tick(&mut self, panes: &[Value], now: Instant) -> Result<()> {
        (self.panes, self.now) = (panes.to_vec(), now);
        let first = *self.first.get_or_insert(now);
        while let Ok((session, request)) = self.failed.1.try_recv() {
            let Some(followed) = self.sessions.get_mut(&session) else { continue };
            match (request["id"].as_str(), request["lost"].as_str()) {
                (Some(id), _) => followed.follower.live.forget(id),
                (_, Some(id)) => followed.follower.live.lose(id, now),
                _ => {}
            }
        }
        while let Ok((key, path, entries)) = self.audits.1.try_recv() {
            self.repair(&key, &path, entries)?;
        }
        let mut hands = Vec::new();
        // A queue let go of ends its thread once the acts already in it are played.
        self.acts.retain(|key, _| panes.iter().any(|pane| pane["pane_id"] == key.as_str()));
        for pane in panes {
            let (Some(key), Some(agent)) = (pane["pane_id"].as_str(), Agent::of(pane)) else { continue };
            if self.replaced(key, pane)? {
                self.sessions.remove(key);
                self.log.forget(key)?;
            }
            let reader = agent.reader();
            if self.sessions.get(key).is_some_and(|followed| followed.writer.reader() != reader.as_deref()) {
                self.sessions.remove(key);
            }
            let logged = || Ok::<_, String>(self.log.session(key)?.and_then(|summary| summary["reader"].as_str().map(str::to_string)));
            if !self.sessions.contains_key(key) && logged()? != reader {
                self.log.retire(key, reader.as_deref())?;
            }
            if let Some(followed) = self.sessions.get_mut(key) {
                followed.seen = now;
                followed.follower.tick(pane, now)?;
                if followed.follower.live.nudge(now) {
                    hands.push((key.to_string(), json!({"op": "keys", "keys": ["enter"]})));
                }
                // The queue goes to the Agent once it can take a message (ADR 0015).
                if followed.follower.state().is_some_and(|state| !matches!(state, "working" | "blocked")) {
                    if let Some((id, text)) = followed.follower.live.hand(SENT, now) {
                        followed.follower.emit_live()?;
                        hands.push((key.to_string(), json!({"op": "send", "text": text, "lost": id})));
                    }
                }
                let events = followed.follower.drain();
                followed.writer.apply(&self.log, &events, Some(pane))?;
                // A new helper reads each Transcript whole once, and every helper does after a turn.
                let working = followed.follower.state() == Some("working");
                let due = followed.writer.audited() != Some(crate::version().as_str()) || followed.working && !working;
                followed.working = working;
                if let (true, false, Some((agent, path))) = (due, followed.auditing, followed.follower.transcript()) {
                    followed.auditing = self.audits.0.send((key.to_string(), agent, path)).is_ok();
                }
                continue;
            }
            let writer = Writer::new(key, &self.log)?;
            let mut follower = Follower::new(agent, FIRST, Box::new(self.source.clone()));
            follower.adopt(&writer.adopted(), now);
            let since = writer.cursor().map(str::to_string);
            follower.start(pane, since.as_deref())?;
            let mut followed = Followed { follower, writer, seen: now, working: false, auditing: false };
            let events = followed.follower.drain();
            followed.writer.apply(&self.log, &events, Some(pane))?;
            self.sessions.insert(key.to_string(), followed);
        }
        let gone: Vec<String> = self
            .sessions
            .iter()
            .filter(|(_, followed)| now.duration_since(followed.seen) > GONE_AFTER)
            .map(|(key, _)| key.clone())
            .collect();
        for key in gone {
            let mut followed = self.sessions.remove(&key).expect("listed above");
            followed.writer.apply(&self.log, &ended(), None)?;
        }
        if self.first.is_some() && now.duration_since(first) > GONE_AFTER {
            self.first = None;
            self.end_left_over()?;
        }
        for (session, request) in hands {
            self.play(&session, request, mpsc::channel().0);
        }
        Ok(())
    }

    /// Ends every session the log holds as running that no Agent here runs: a follower that
    /// stopped with sesh-mux, or before its Agent did, could not say so itself.
    fn end_left_over(&mut self) -> Result<()> {
        for summary in self.log.sessions_since(0)? {
            let Some(key) = summary["session"].as_str() else { continue };
            if summary["state"] != "ended" && !self.sessions.contains_key(key) {
                Writer::new(key, &self.log)?.apply(&self.log, &ended(), None)?;
            }
        }
        Ok(())
    }

    /// Whether `pane` runs another Agent than the one its Session log is of. sesh-mux gives a closed
    /// pane's id to the next, and Sesh names each Agent it starts apart from the others there.
    fn replaced(&self, key: &str, pane: &Value) -> Result<bool> {
        let Some(name) = pane["name"].as_str() else { return Ok(false) };
        let logged = match self.sessions.get(key) {
            Some(followed) => followed.writer.name().map(str::to_string),
            None => self.log.session(key)?.and_then(|summary| summary["name"].as_str().map(str::to_string)),
        };
        Ok(logged.is_some_and(|logged| logged != name))
    }

    /// Puts back every entry of the Transcript, read whole, that the log lacks between the first
    /// and the last it holds, as a parser fixed since put them there. Entries past the last are
    /// for the follower to read.
    fn repair(&mut self, key: &str, path: &Path, entries: Option<Vec<Entry>>) -> Result<()> {
        let Some(followed) = self.sessions.get_mut(key) else { return Ok(()) };
        followed.auditing = false;
        let (Some(entries), true) = (entries, followed.follower.transcript().is_some_and(|(_, now)| now == path)) else {
            return followed.writer.set_audited(&self.log, &crate::version());
        };
        let held = self.log.entries(key)?;
        let shown: Vec<bool> = entries.iter().map(|entry| held.contains(&entry.id)).collect();
        if let (Some(first), Some(last)) = (shown.iter().position(|&shown| shown), shown.iter().rposition(|&shown| shown)) {
            for at in (first..=last).filter(|&at| !shown[at]) {
                let (entry, after) = (&entries[at], entries[at - 1].id.clone());
                let body = serde_json::to_value(entry.clipped()).unwrap_or_default();
                self.log.change(key, Change::Restore { entry: entry.id.clone(), body, after })?;
                // A message the device still shows as waiting is the one restored.
                if entry.kind == "user" && followed.follower.live.deliver(entry, self.now).is_some() {
                    followed.follower.emit_live()?;
                }
            }
            let events = followed.follower.drain();
            followed.writer.apply(&self.log, &events, None)?;
        }
        followed.writer.set_audited(&self.log, &crate::version())
    }

    /// Plays what a device asked into the session's pane off the follower's loop, since a stop
    /// or an answer takes seconds; `reply` gets the `done` or `error` line once it is played.
    pub fn act(&mut self, session: &str, request: Value, reply: mpsc::Sender<Value>) {
        if self.leaving.is_some() {
            let _ = reply.send(json!({"t": "leaving", "op": request["op"]}));
            return;
        }
        if let Some(asked) = request["request"].as_str() {
            if self.taken.iter().any(|taken| taken == asked) {
                return drop(reply.send(json!({"t": "done", "op": request["op"], "session": session})));
            }
            self.taken.push_back(asked.to_string());
            if self.taken.len() > TAKEN {
                self.taken.pop_front();
            }
        }
        match self.message(session, &request) {
            Ok(Some(play)) => self.play(session, play, reply),
            Ok(None) => drop(reply.send(json!({"t": "done", "op": request["op"], "session": session}))),
            Err(err) => drop(reply.send(json!({"t": "error", "op": request["op"], "message": err}))),
        }
    }

    /// What an act does to the session's messages (ADR 0015), and what then goes to the pane.
    fn message(&mut self, session: &str, request: &Value) -> Result<Option<Value>> {
        let (op, id) = (request["op"].as_str().unwrap_or_default(), request["id"].as_str().unwrap_or_default());
        // A message is played once: one the log holds already, from this follower or one before
        // it, was taken, unless the Agent lost it and the user sends it again.
        if op == "send" && !id.is_empty() && self.log.item(session, id)?.is_some_and(|item| item["gone"] == false && item["entry"]["state"] != LOST) {
            return Ok(None);
        }
        let ours = matches!(op, "unqueue" | "hand");
        let followed = match self.sessions.get_mut(session) {
            Some(followed) if ours || op == "send" && !id.is_empty() => followed,
            None if ours => return Err(format!("the follower does not follow {session}")),
            _ => return Ok(Some(request.clone())),
        };
        let (follower, now) = (&mut followed.follower, self.now);
        let busy = follower.state() == Some("working");
        let text = request["text"].as_str().unwrap_or_default();
        let state = if busy { HANDED } else { SENT };
        let play = match op {
            "send" if busy && follower.agent().spec().queues => {
                follower.live.message(id, text, QUEUED, now);
                None
            }
            "send" => {
                follower.live.message(id, text, state, now);
                Some(request.clone())
            }
            "unqueue" if follower.live.unqueue(id) => None,
            "unqueue" => return Err("the Agent has that message already".into()),
            _ => follower.live.hand(state, now).map(|(id, text)| json!({"op": "send", "text": text, "lost": id})),
        };
        follower.emit_live()?;
        let events = follower.drain();
        followed.writer.apply(&self.log, &events, None)?;
        Ok(play)
    }

    /// Plays `request` on the pane's own thread, after the acts before it.
    fn play(&mut self, session: &str, request: Value, reply: mpsc::Sender<Value>) {
        let pane = self.panes.iter().find(|pane| pane["pane_id"] == session).cloned();
        let (hands, playing, failed) = (&self.hands, &self.playing, &self.failed.0);
        let queue = self.acts.entry(session.to_string()).or_insert_with(|| {
            let (queue, jobs) = mpsc::channel::<Job>();
            let (mut source, session, playing, failed) = (hands(), session.to_string(), playing.clone(), failed.clone());
            std::thread::spawn(move || {
                for (request, pane, reply) in jobs {
                    let line = match crate::act::act(source.as_mut(), &session, pane.as_ref(), &request) {
                        Ok(()) => json!({"t": "done", "op": request["op"], "session": session}),
                        Err(err) => {
                            let _ = failed.send((session.clone(), request.clone()));
                            json!({"t": "error", "op": request["op"], "message": err})
                        }
                    };
                    let _ = reply.send(line);
                    playing.fetch_sub(1, Ordering::SeqCst);
                }
            });
            queue
        });
        self.playing.fetch_add(1, Ordering::SeqCst);
        let _ = queue.send((request, pane, reply));
    }

    /// Copies Transcripts for a device (ADR 0020) off the follower's loop, since a Vault indexes
    /// what it takes; `reply` gets the `done` line with the answer, or the `error` line.
    pub fn copy(&mut self, request: Value, reply: mpsc::Sender<Value>) {
        if self.leaving.is_some() {
            return drop(reply.send(json!({"t": "leaving", "op": request["op"]})));
        }
        let (panes, playing) = (self.panes.clone(), self.playing.clone());
        playing.fetch_add(1, Ordering::SeqCst);
        std::thread::spawn(move || {
            let answer = match request["op"].as_str() {
                Some("store") => crate::copy::store(&request),
                _ => crate::copy::transcripts(&panes, &request),
            };
            let line = match answer {
                Ok(mut line) => {
                    (line["t"], line["op"]) = ("done".into(), request["op"].clone());
                    line
                }
                Err(err) => json!({"t": "error", "op": request["op"], "message": err}),
            };
            let _ = reply.send(line);
            playing.fetch_sub(1, Ordering::SeqCst);
        });
    }

    /// Whether this follower was asked to leave and every act it took is answered.
    fn left(&self) -> bool {
        self.leaving.is_some() && self.playing.load(Ordering::SeqCst) == 0
    }

    /// Items before `ord`, read from the Transcript when the log holds too few.
    pub fn page(&mut self, session: &str, ord: i64, limit: usize) -> Result<(Vec<Value>, bool)> {
        let page = self.log.page(session, ord, limit)?;
        if page.len() >= limit {
            return Ok((page, true));
        }
        let Some((agent, path)) = self.sessions.get(session).and_then(|followed| followed.follower.transcript()) else {
            return Ok((page, false));
        };
        let Some(oldest) = self.log.first_entry(session)? else {
            return Ok((page, false));
        };
        let mut transcript = Transcript::new(agent, path);
        let Some((older, more)) = transcript.history(&oldest, limit).map_err(|err| err.to_string())? else {
            return Ok((page, false));
        };
        let start = self.log.first_ord(session)?.unwrap_or(0);
        let count = older.len() as i64;
        for (index, entry) in older.iter().enumerate() {
            let line = crate::follower::entry_line(entry);
            let mut body = line.clone();
            body.as_object_mut().map(|body| body.remove("t"));
            self.log.put_item(session, &entry.id, Some(start - count + index as i64), true, Some(&entry.id), &body)?;
        }
        Ok((self.log.page(session, ord, limit)?, more))
    }
}

// MARK: serve

/// Starts the follower unless one of this build or a newer one answers, and returns once it does.
pub fn serve(foreground: bool, record: Option<(PathBuf, String)>) -> Result<i32> {
    if UnixStream::connect(socket()).is_ok_and(|running| !took_over(running)) {
        return Ok(0);
    }
    if foreground {
        return run(record);
    }
    std::fs::create_dir_all(home()).map_err(|err| err.to_string())?;
    let log = OpenOptions::new().create(true).append(true).open(home().join("follower.log")).map_err(|err| err.to_string())?;
    let mut command = Command::new(std::env::current_exe().map_err(|err| err.to_string())?);
    command.args(["serve", "--foreground"]);
    if let Some((dir, pane)) = &record {
        command.arg("--record").arg(dir).arg("--pane").arg(pane);
    }
    command
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(log)
        .process_group(0)
        .spawn()
        .map_err(|err| format!("could not start the follower: {err}"))?;
    let started = Instant::now();
    while started.elapsed() < START_WAIT {
        if UnixStream::connect(socket()).is_ok() {
            return Ok(0);
        }
        std::thread::sleep(TICK);
    }
    Err("the follower did not start; see ~/.sesh/follower.log".into())
}

/// Asks a follower of an older build to leave and waits until it has hung up, so the log
/// it kept goes on under this build; a follower of this build or a newer one stays.
fn took_over(running: UnixStream) -> bool {
    let _ = running.set_read_timeout(Some(START_WAIT));
    let mut lines = BufReader::new(&running).lines();
    let _ = writeln!(&running, "{}", json!({"op": "hello"}));
    let hello: Value = lines.next().and_then(|line| serde_json::from_str(&line.ok()?).ok()).unwrap_or_default();
    if hello["build"].as_u64().unwrap_or(0) >= build() {
        return false;
    }
    let _ = writeln!(&running, "{}", json!({"op": "leave", "build": build()}));
    let _ = running.set_read_timeout(Some(LEAVE_WAIT + START_WAIT));
    lines.map_while(std::result::Result::ok).for_each(drop);
    true
}

fn run(record: Option<(PathBuf, String)>) -> Result<i32> {
    std::fs::create_dir_all(home()).map_err(|err| err.to_string())?;
    let lock = File::create(home().join("follower.lock")).map_err(|err| err.to_string())?;
    let started = Instant::now();
    while lock.try_lock().is_err() {
        if started.elapsed() > START_WAIT {
            return Ok(0);
        }
        std::thread::sleep(TICK);
    }
    let log = Log::open(&home().join("sessions.db"))?;
    let path = socket();
    let _ = std::fs::remove_file(&path);
    let listener = UnixListener::bind(&path).map_err(|err| format!("{}: {err}", path.display()))?;
    listener.set_nonblocking(true).map_err(|err| err.to_string())?;
    let source: Rc<RefCell<dyn Source>> = match record {
        Some((dir, pane)) => Rc::new(RefCell::new(Recorder::new(&dir, pane)?)),
        None => Rc::new(RefCell::new(crate::listen::Listening::new(Mux, crate::listen::socket()))),
    };
    let mut machine = Machine::new(log, Shared(source.clone()));
    let mut clients: Vec<Client> = Vec::new();
    let mut busy = Instant::now();
    let mut ticks = 0u32;
    let mut panes: Vec<Value> = Vec::new();
    let mut listed = Instant::now();
    loop {
        let started = Instant::now();
        accept(&listener, &mut clients);
        if ticks % LIST_EVERY == 0 {
            match source.borrow_mut().panes() {
                Ok(now) => (panes, listed) = (now, started),
                Err(_) if started.duration_since(listed) > MUX_GONE_AFTER => panes.clear(),
                Err(_) => {}
            }
        }
        ticks += 1;
        if let Err(err) = machine.tick(&panes, started) {
            eprintln!("{err}");
        }
        if let Some(recorder) = source.borrow_mut().recorder() {
            recorder.transcripts(&panes);
        }
        // Read before serving, so the replies to every act played go out below.
        let left = machine.left();
        for client in &mut clients {
            client.serve(&mut machine);
        }
        clients.retain(|client| client.open);
        let answered = left && clients.iter().all(|client| client.write.is_empty());
        if answered || machine.leaving.is_some_and(|since| since.elapsed() > LEAVE_WAIT) {
            let _ = std::fs::remove_file(&path);
            return Ok(0);
        }
        if !clients.is_empty() {
            busy = Instant::now();
        } else if busy.elapsed() > IDLE_EXIT {
            let _ = std::fs::remove_file(&path);
            return Ok(0);
        }
        // Until the next tick, a device is answered as soon as it asks, and a long answer goes on
        // as soon as the device's socket takes more.
        while let Some(rest) = TICK.checked_sub(started.elapsed()) {
            let mut reads = vec![listener.as_raw_fd()];
            reads.extend(clients.iter().filter(|client| !client.done_asking).map(|client| client.stream.as_raw_fd()));
            let writes: Vec<_> = clients.iter().filter(|client| !client.write.is_empty()).map(|client| client.stream.as_raw_fd()).collect();
            if !crate::poll::ready(&reads, &writes, rest) {
                break;
            }
            accept(&listener, &mut clients);
            for client in &mut clients {
                client.serve(&mut machine);
            }
            clients.retain(|client| client.open);
        }
    }
}

fn accept(listener: &UnixListener, clients: &mut Vec<Client>) {
    while let Ok((stream, _)) = listener.accept() {
        if stream.set_nonblocking(true).is_ok() {
            clients.push(Client::new(stream));
        }
    }
}

// MARK: devices

struct Client {
    stream: UnixStream,
    read: Vec<u8>,
    write: Vec<u8>,
    open: bool,
    /// The last summary this device has, and whether it wants every session's or only those
    /// it watches; and the last item it has of each watched session.
    summaries: i64,
    all: bool,
    watched: HashMap<String, i64>,
    rest: HashMap<String, Rest>,
    pinged: Instant,
    done_asking: bool,
    /// Replies to this device's acts, as their threads finish them.
    replies: (mpsc::Sender<Value>, mpsc::Receiver<Value>),
    /// The Vaults this device follows over the same connection, by the folder it named.
    vaults: HashMap<String, FollowedVault>,
}

/// What a watch has still to send, by id, so an item rewritten meanwhile goes as it is now.
struct Rest {
    /// The newest last.
    ids: Vec<String>,
    /// The number items carry when they go out of order to a device that resumes: none may move
    /// it past one still to come, or a drop between them would lose it; `synced` moves it.
    clamp: Option<i64>,
    seen: i64,
    took: Duration,
}

/// A Vault a device follows: its records after the last number it has.
struct FollowedVault {
    vault: crate::vault::Vault,
    since: i64,
    version: Option<i64>,
    moved: Option<Value>,
}

impl Client {
    fn new(stream: UnixStream) -> Self {
        Client { stream, read: Vec::new(), write: Vec::new(), open: true, summaries: 0, all: false, watched: HashMap::new(), rest: HashMap::new(), pinged: Instant::now(), done_asking: false, replies: mpsc::channel(), vaults: HashMap::new() }
    }

    fn send(&mut self, line: &Value) {
        self.write.extend_from_slice(line.to_string().as_bytes());
        self.write.push(b'\n');
    }

    fn serve(&mut self, machine: &mut Machine) {
        let mut buffer = [0u8; 4096];
        while !self.done_asking {
            match self.stream.read(&mut buffer) {
                // A device that has said all it wants still listens.
                Ok(0) => self.done_asking = true,
                Ok(count) => self.read.extend_from_slice(&buffer[..count]),
                Err(err) if err.kind() == ErrorKind::WouldBlock => break,
                Err(_) => return self.open = false,
            }
        }
        while let Some(end) = self.read.iter().position(|&byte| byte == b'\n') {
            let line: Vec<u8> = self.read.drain(..=end).collect();
            if let Ok(request) = serde_json::from_slice::<Value>(&line) {
                if let Err(err) = self.request(machine, &request) {
                    self.send(&json!({"t": "error", "op": request["op"], "message": err}));
                }
            }
        }
        while let Ok(reply) = self.replies.1.try_recv() {
            self.send(&reply);
        }
        if let Err(err) = self.push(machine) {
            self.send(&json!({"t": "error", "message": err}));
        }
        if self.pinged.elapsed() > PING {
            self.send(&json!({"t": "ping"}));
            self.pinged = Instant::now();
        }
        while !self.write.is_empty() {
            match self.stream.write(&self.write) {
                Ok(0) => return self.open = false,
                Ok(count) => drop(self.write.drain(..count)),
                Err(err) if err.kind() == ErrorKind::WouldBlock => break,
                Err(_) => return self.open = false,
            }
        }
    }

    fn request(&mut self, machine: &mut Machine, request: &Value) -> Result<()> {
        let session = request["session"].as_str().unwrap_or_default().to_string();
        match request["op"].as_str().unwrap_or_default() {
            "hello" => {
                self.send(&json!({"t": "hello", "protocol": PROTOCOL, "version": crate::version(), "build": build()}));
                self.all = request["sessions"] == true;
            }
            "leave" => {
                if request["build"].as_u64().unwrap_or(0) > build() {
                    machine.leaving.get_or_insert_with(Instant::now);
                }
            }
            "watch" => {
                if let Some(mut summary) = machine.log.session(&session)? {
                    summary["t"] = "session".into();
                    summary["session"] = session.clone().into();
                    self.send(&summary);
                }
                let asked = Instant::now();
                let since = request["since"].as_i64().unwrap_or(0);
                // After a long gap the newest items come first and the device pages back for the rest.
                let resumes = since > 0
                    && (machine.log.base()?..=machine.log.head()?).contains(&since)
                    && machine.log.count_since(&session, since, OPENING + 1)? <= OPENING;
                let (mut lines, seen) = if resumes {
                    let lines = machine.log.items_since(&session, since)?;
                    let seen = lines.last().and_then(|line| line["seq"].as_i64()).unwrap_or(since);
                    (lines, seen)
                } else {
                    (machine.log.last(&session, OPENING)?, machine.log.head()?)
                };
                let clamp = (resumes && lines.len() > LATEST).then_some(since);
                if lines.len() > LATEST {
                    lines.sort_by_key(|line| (line["gone"] == true, std::cmp::Reverse(line["ord"].as_i64())));
                }
                let older = lines.split_off(lines.len().min(LATEST));
                for line in &mut lines {
                    clamp.inspect(|since| line["seq"] = (*since).into());
                    self.send(line);
                }
                if !resumes {
                    self.send(&json!({"t": "opened", "session": session, "seq": seen}));
                } else if clamp.is_some() {
                    self.send(&json!({"t": "latest", "session": session}));
                }
                self.watched.insert(session.clone(), seen);
                let ids = older.iter().rev().filter_map(|line| line["id"].as_str().map(str::to_string)).collect();
                self.rest.insert(session.clone(), Rest { ids, clamp, seen, took: asked.elapsed() });
                self.more(machine, &session, if request["batch"] == true { 0 } else { OPENING })?;
            }
            "more" => self.more(machine, &session, if request["all"] == true { OPENING } else { BATCH })?,
            "unwatch" => {
                self.watched.remove(&session);
                self.rest.remove(&session);
            }
            "vault" => {
                let dir = request["dir"].as_str().unwrap_or_default().to_string();
                match crate::vault::Vault::open(expand(&dir), false) {
                    Ok(vault) => drop(self.vaults.insert(dir, FollowedVault { vault, since: request["since"].as_i64().unwrap_or(0), version: None, moved: None })),
                    Err(err) => self.send(&json!({"t": "vault_error", "vault": dir, "message": err.to_string()})),
                }
            }
            "unvault" => drop(self.vaults.remove(request["dir"].as_str().unwrap_or_default())),
            "page" => {
                let before = request["before"].as_i64().unwrap_or(i64::MAX);
                let limit = request["limit"].as_u64().unwrap_or(OPENING as u64) as usize;
                let (items, more) = machine.page(&session, before, limit)?;
                for line in &items {
                    self.send(line);
                }
                self.send(&json!({"t": "page_done", "session": session, "before": before, "more": more}));
            }
            op if crate::act::OPS.contains(&op) => machine.act(&session, request.clone(), self.replies.0.clone()),
            "transcripts" | "store" => machine.copy(request.clone(), self.replies.0.clone()),
            other => return Err(format!("unknown op {other:?}")),
        }
        Ok(())
    }

    /// The next `count` of the items a watch has still to send, then `more`, or `synced` after the last.
    fn more(&mut self, machine: &Machine, session: &str, count: usize) -> Result<()> {
        let asked = Instant::now();
        let Some(mut rest) = self.rest.remove(session) else { return Ok(()) };
        for id in rest.ids.split_off(rest.ids.len().saturating_sub(count)).iter().rev() {
            let Some(mut line) = machine.log.item(session, id)? else { continue };
            rest.clamp.inspect(|since| line["seq"] = (*since).into());
            self.send(&line);
        }
        rest.took += asked.elapsed();
        if rest.ids.is_empty() {
            self.send(&json!({"t": "synced", "session": session, "seq": rest.seen, "ms": rest.took.as_millis() as u64}));
        } else {
            self.send(&json!({"t": "more", "session": session}));
            self.rest.insert(session.to_string(), rest);
        }
        Ok(())
    }

    fn push(&mut self, machine: &Machine) -> Result<()> {
        let lines = machine.log.sessions_since(self.summaries)?;
        if let Some(last) = lines.last().and_then(|line| line["seq"].as_i64()) {
            self.summaries = last;
        }
        for line in &lines {
            let key = line["session"].as_str().unwrap_or_default();
            if self.all || self.watched.contains_key(key) {
                self.send(line);
            }
        }
        let watched: Vec<(String, i64)> = self.watched.iter().map(|(key, seq)| (key.clone(), *seq)).collect();
        for (session, seen) in watched {
            let lines = machine.log.items_since(&session, seen)?;
            if let Some(last) = lines.last().and_then(|line| line["seq"].as_i64()) {
                self.watched.insert(session, last);
            }
            for line in &lines {
                self.send(line);
            }
        }
        self.push_vaults();
        Ok(())
    }

    /// Each followed Vault's records written since this device last heard, then its head, all
    /// marked with the folder it named; once at the start even when there are none.
    fn push_vaults(&mut self) {
        let mut lines = Vec::new();
        for (dir, followed) in &mut self.vaults {
            let moved = followed.vault.moved();
            let marked = moved != followed.moved;
            followed.moved = moved;
            let pulled = followed.vault.data_version().and_then(|now| {
                if followed.version == Some(now) {
                    return Ok(marked.then_some((Vec::new(), followed.since)));
                }
                let (records, head) = followed.vault.pull(followed.since)?;
                let first = followed.version.is_none();
                followed.version = Some(now);
                Ok((first || marked || !records.is_empty()).then_some((records, head)))
            });
            match pulled {
                Ok(Some((records, head))) => {
                    followed.since = head;
                    lines.extend(records.iter().map(crate::vault::Record::line).chain([followed.vault.head_line(head)]).map(|mut line| {
                        line["vault"] = dir.clone().into();
                        line
                    }));
                }
                Ok(None) => {}
                Err(err) => lines.push(json!({"t": "vault_error", "vault": dir, "message": err.to_string()})),
            }
        }
        for line in &lines {
            self.send(line);
        }
    }
}

/// `~/` in a folder a device named, which no shell expanded on its way here.
pub(crate) fn expand(dir: &str) -> PathBuf {
    match dir.strip_prefix("~/") {
        Some(rest) => std::env::var_os("HOME").map(PathBuf::from).unwrap_or_default().join(rest),
        None => PathBuf::from(dir),
    }
}

// MARK: attach

/// Joins stdin and stdout to the follower's socket, starting the follower first if need be.
/// `requests` go first, so a device that cannot write to a running command's stdin can still
/// say what it wants: every session's summary, or sessions to watch from a sequence number.
pub fn attach(requests: &[Value]) -> Result<i32> {
    let stream = connect()?;
    let mut reader = stream.try_clone().map_err(|err| err.to_string())?;
    let mut writer = stream;
    for request in requests {
        writeln!(writer, "{request}").map_err(|err| err.to_string())?;
    }
    std::thread::spawn(move || {
        let _ = std::io::copy(&mut std::io::stdin().lock(), &mut writer);
        let _ = writer.shutdown(std::net::Shutdown::Write);
    });
    let mut out = std::io::stdout().lock();
    let mut buffer = [0u8; 8192];
    loop {
        match reader.read(&mut buffer) {
            Ok(0) | Err(_) => return Ok(0),
            Ok(count) => {
                if out.write_all(&buffer[..count]).and_then(|()| out.flush()).is_err() {
                    return Ok(0);
                }
            }
        }
    }
}

/// One request from a device that runs a command of its own for each, as the phone must
/// (ADR 0012): `page` prints the page's lines, a copy its answer, and an act or a copy fails with
/// the follower's error. What a leaving follower refuses goes to the newer one once it answers.
pub fn ask(request: &Value) -> Result<i32> {
    // Asked again after a silent hang-up, the request keeps its id, so it is played once.
    let stamp = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_nanos();
    let mut request = request.clone();
    request["request"] = format!("{}.{stamp}", std::process::id()).into();
    let request = &request;
    let mut stream = connect()?;
    let deadline = Instant::now() + LEAVE_WAIT + START_WAIT;
    loop {
        if let Some(code) = ask_once(stream, request)? {
            return Ok(code);
        }
        if Instant::now() > deadline {
            return Err("the follower would not take it".into());
        }
        stream = loop {
            std::thread::sleep(TICK);
            match UnixStream::connect(socket()) {
                Ok(stream) => break stream,
                Err(_) if Instant::now() < deadline => {}
                Err(_) => break connect()?,
            }
        };
    }
}

/// `request` asked once; nothing when the follower is leaving and took no act, or left before
/// it read the request, as one does that connected in its last tick.
fn ask_once(mut stream: UnixStream, request: &Value) -> Result<Option<i32>> {
    if writeln!(stream, "{request}").is_err() {
        return Ok(None);
    }
    let page = request["op"] == "page";
    // An act's answer is that it was played; any other request's is the lines it prints.
    let prints = !crate::act::OPS.contains(&request["op"].as_str().unwrap_or_default());
    let mut out = std::io::stdout().lock();
    let mut heard = false;
    for line in BufReader::new(stream).lines() {
        heard = true;
        let line = line.map_err(|err| err.to_string())?;
        let value: Value = serde_json::from_str(&line).unwrap_or_default();
        if prints && (page || !matches!(value["t"].as_str(), Some("error" | "leaving"))) {
            writeln!(out, "{line}").map_err(|err| err.to_string())?;
        }
        match value["t"].as_str() {
            Some("leaving") => return Ok(None),
            Some("error") if !page => return Err(value["message"].as_str().unwrap_or("the follower failed").to_string()),
            Some("page_done" | "error" | "done") => return Ok(Some(0)),
            _ => {}
        }
    }
    match (page, heard) {
        (true, _) => Ok(Some(0)),
        (false, false) => Ok(None),
        (false, true) => Err("the follower hung up".into()),
    }
}

/// The follower's socket, once one answers on it: a follower that was answering may be handing
/// over to a newer build, which binds the socket a moment after it leaves.
fn connect() -> Result<UnixStream> {
    serve(false, None)?;
    let deadline = Instant::now() + START_WAIT;
    loop {
        match UnixStream::connect(socket()) {
            Ok(stream) => return Ok(stream),
            Err(_) if Instant::now() < deadline => std::thread::sleep(TICK),
            Err(err) => return Err(format!("the follower does not answer: {err}")),
        }
    }
}

// MARK: recording

/// One pane's share of sesh-mux's answers and its Transcript's growth, timed, for replaying the
/// session in a test; other panes are left out, since they hold other conversations.
pub struct Recorder {
    file: File,
    started: Instant,
    sizes: HashMap<String, u64>,
    pane: String,
}

impl Recorder {
    fn new(dir: &Path, pane: String) -> Result<Self> {
        std::fs::create_dir_all(dir).map_err(|err| err.to_string())?;
        let stamp = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_secs();
        let file = File::create(dir.join(format!("{stamp}.jsonl"))).map_err(|err| err.to_string())?;
        Ok(Recorder { file, started: Instant::now(), sizes: HashMap::new(), pane })
    }

    fn write(&mut self, mut event: Value) {
        event["at"] = (self.started.elapsed().as_millis() as u64).into();
        let _ = writeln!(self.file, "{event}");
    }

    /// Whole lines added to each followed Transcript since the last look.
    fn transcripts(&mut self, panes: &[Value]) {
        let paths: Vec<String> = panes.iter().filter(|pane| pane["pane_id"] == self.pane.as_str()).filter_map(transcript_path).collect();
        for path in paths {
            let Ok(file) = File::open(&path) else { continue };
            let size = file.metadata().map(|meta| meta.len()).unwrap_or(0);
            let known = *self.sizes.entry(path.clone()).or_insert(0);
            if size <= known {
                continue;
            }
            let mut reader = BufReader::new(file);
            let _ = std::io::Seek::seek(&mut reader, std::io::SeekFrom::Start(known));
            let mut added = String::new();
            let mut line = String::new();
            let mut read = 0;
            while reader.read_line(&mut line).unwrap_or(0) > 0 && line.ends_with('\n') {
                read += line.len();
                if parsed(&line) {
                    added.push_str(&line);
                }
                line.clear();
            }
            self.sizes.insert(path.clone(), known + read as u64);
            if !added.is_empty() {
                self.write(json!({"transcript": path, "lines": added}));
            }
        }
    }
}

/// Whether a Transcript line is one the parsers read. Claude also records its whole system
/// prompt, the user's instructions and email among it, which a recording must never keep.
fn parsed(line: &str) -> bool {
    let Ok(value) = serde_json::from_str::<Value>(line) else { return false };
    if value["isMeta"] == true {
        return crate::block_text(&value["message"]["content"]).starts_with("[Image: source: ");
    }
    match value["type"].as_str() {
        Some("user" | "assistant" | "queue-operation") => true,
        Some("attachment") => value["attachment"]["type"] == "queued_command",
        Some(_) => false,
        // Codex and pi lines carry no Claude type.
        None => true,
    }
}

impl Source for Recorder {
    fn panes(&mut self) -> Result<Vec<Value>> {
        let panes = Mux.panes()?;
        let mine: Vec<&Value> = panes.iter().filter(|pane| pane["pane_id"] == self.pane.as_str()).collect();
        self.write(json!({"panes": mine}));
        Ok(panes)
    }

    fn read(&mut self, pane_id: &str, ansi: bool) -> Result<String> {
        let screen = Mux.read(pane_id, ansi)?;
        if pane_id == self.pane {
            self.write(json!({"read": pane_id, "ansi": ansi, "screen": screen}));
        }
        Ok(screen)
    }

    fn input(&mut self, pane_id: &str, input: &Input) -> Result<()> {
        Mux.input(pane_id, input)
    }

    fn call(&mut self, method: &str, params: Value) -> std::result::Result<Value, Value> {
        Mux.call(method, params)
    }

    fn recorder(&mut self) -> Option<&mut Recorder> {
        Some(self)
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Mutex;

    use super::*;
    use crate::follower::Input;

    /// sesh-mux with nothing to list or read; the test hands it the panes itself.
    struct Quiet;

    impl Source for Quiet {
        fn panes(&mut self) -> Result<Vec<Value>> {
            Ok(Vec::new())
        }

        fn read(&mut self, _: &str, _: bool) -> Result<String> {
            Err("nothing on screen".into())
        }

        fn input(&mut self, _: &str, _: &Input) -> Result<()> {
            Err("the follower's own Source takes no input".into())
        }
    }

    /// sesh-mux taking its time over every input.
    struct Slow(Arc<Mutex<Vec<Input>>>);

    impl Source for Slow {
        fn panes(&mut self) -> Result<Vec<Value>> {
            Ok(Vec::new())
        }

        fn read(&mut self, _: &str, _: bool) -> Result<String> {
            Ok(String::new())
        }

        fn input(&mut self, _: &str, input: &Input) -> Result<()> {
            std::thread::sleep(Duration::from_millis(500));
            self.0.lock().unwrap().push(input.clone());
            Ok(())
        }
    }

    /// sesh-mux refusing every input.
    struct Broken;

    impl Source for Broken {
        fn panes(&mut self) -> Result<Vec<Value>> {
            Ok(Vec::new())
        }

        fn read(&mut self, _: &str, _: bool) -> Result<String> {
            Ok(String::new())
        }

        fn input(&mut self, _: &str, _: &Input) -> Result<()> {
            Err("no such pane".into())
        }
    }

    /// sesh-mux noting every input at once.
    struct Noted(Arc<Mutex<Vec<Input>>>);

    impl Source for Noted {
        fn panes(&mut self) -> Result<Vec<Value>> {
            Ok(Vec::new())
        }

        fn read(&mut self, _: &str, _: bool) -> Result<String> {
            Ok(String::new())
        }

        fn input(&mut self, _: &str, input: &Input) -> Result<()> {
            self.0.lock().unwrap().push(input.clone());
            Ok(())
        }
    }

    #[test]
    fn a_vault_followed_on_the_same_connection_sends_what_changed_marked_with_its_folder() {
        let dir = std::env::temp_dir().join(format!("sesh-vault-follow-{}", std::process::id()));
        let folder = dir.join("hobby");
        let mut written = crate::vault::Vault::open(&folder, true).unwrap();
        let change = |id: &str| serde_json::from_value::<crate::vault::Change>(json!({"id": id, "kind": "task", "body": {"title": id}, "base": 0})).unwrap();
        written.push(None, vec![change("t1")]).unwrap();
        let mut machine = Machine::new(Log::open(&dir.join("sessions.db")).unwrap(), Shared(Rc::new(RefCell::new(Quiet))));
        let mut client = Client::new(UnixStream::pair().unwrap().0);
        let named = folder.display().to_string();
        let heard = |client: &mut Client, machine: &mut Machine| {
            client.push(machine).unwrap();
            let lines: Vec<Value> = String::from_utf8(std::mem::take(&mut client.write)).unwrap().lines().map(|line| serde_json::from_str(line).unwrap()).collect();
            lines.iter().map(|line| format!("{}:{}", line["t"].as_str().unwrap(), line["id"].as_str().unwrap_or(""))).collect::<Vec<_>>()
        };
        client.request(&mut machine, &json!({"op": "vault", "dir": named, "since": 0})).unwrap();
        let first = heard(&mut client, &mut machine);
        let quiet = heard(&mut client, &mut machine);
        written.push(None, vec![change("t2")]).unwrap();
        let later = heard(&mut client, &mut machine);
        client.request(&mut machine, &json!({"op": "unvault", "dir": named})).unwrap();
        written.push(None, vec![change("t3")]).unwrap();
        let after = heard(&mut client, &mut machine);
        let marked = client.vaults.is_empty();
        client.request(&mut machine, &json!({"op": "vault", "dir": named, "since": 3})).unwrap();
        heard(&mut client, &mut machine);
        std::fs::write(folder.join(crate::vault::MOVED), r#"{"alias": "vps-2"}"#).unwrap();
        let moved = heard(&mut client, &mut machine);
        let once = heard(&mut client, &mut machine);
        std::fs::remove_dir_all(&dir).unwrap();
        assert_eq!(first, ["record:t1", "head:"]);
        assert!(quiet.is_empty(), "{quiet:?}");
        assert_eq!(later, ["record:t2", "head:"]);
        assert!(after.is_empty() && marked);
        assert_eq!(moved, ["head:"], "a move is told at once, though no record changed");
        assert!(once.is_empty(), "{once:?}");
    }

    #[test]
    fn a_device_back_after_a_long_gap_gets_the_newest_items_afresh() {
        let dir = std::env::temp_dir().join(format!("sesh-gap-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let mut machine = Machine::new(Log::open(&dir.join("sessions.db")).unwrap(), Shared(Rc::new(RefCell::new(Quiet))));
        let put = |log: &Log, from: usize, count: usize| {
            for n in from..from + count {
                log.put_item("w1:p1", &format!("i{n}"), None, true, None, &json!({"kind": "assistant", "text": n.to_string()})).unwrap();
            }
        };
        put(&machine.log, 0, 1);
        let held = machine.log.head().unwrap();
        let watch = |machine: &mut Machine| {
            let mut client = Client::new(UnixStream::pair().unwrap().0);
            client.request(machine, &json!({"op": "watch", "session": "w1:p1", "since": held})).unwrap();
            String::from_utf8(client.write).unwrap().lines().map(|line| serde_json::from_str(line).unwrap()).collect::<Vec<Value>>()
        };
        put(&machine.log, 1, 2);
        let short = watch(&mut machine);
        put(&machine.log, 3, 20);
        let resumed = watch(&mut machine);
        let resumed_to = machine.log.head().unwrap();
        put(&machine.log, 23, OPENING);
        let long = watch(&mut machine);
        std::fs::remove_dir_all(&dir).unwrap();
        let kinds = |lines: &[Value]| lines.iter().map(|line| line["t"].as_str().unwrap().to_string()).collect::<Vec<_>>();
        let ids = |lines: &[Value]| lines.iter().filter_map(|line| line["id"].as_str().map(str::to_string)).collect::<Vec<_>>();
        let newest_first = |from: usize, to: usize| (from..=to).rev().map(|n| format!("i{n}")).collect::<Vec<_>>();
        assert_eq!(kinds(&short), ["item", "item", "synced"]);
        assert_eq!(ids(&short), ["i1", "i2"]);
        assert_eq!(resumed[LATEST]["t"], "latest");
        assert_eq!(ids(&resumed), newest_first(1, 22));
        assert!(resumed.iter().filter(|line| line["t"] == "item").all(|line| line["seq"] == held), "a drop midway resumes from the start");
        assert_eq!(resumed.last().unwrap()["seq"], resumed_to);
        assert_eq!(long.len(), OPENING + 2);
        assert_eq!(long[LATEST]["t"], "opened");
        assert_eq!(ids(&long), newest_first(23, 22 + OPENING));
        assert_eq!(long.last().unwrap()["t"], "synced");
    }

    #[test]
    fn a_session_caught_up_in_batches_sends_each_item_once_and_as_it_is_now() {
        let dir = std::env::temp_dir().join(format!("sesh-batch-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let mut machine = Machine::new(Log::open(&dir.join("sessions.db")).unwrap(), Shared(Rc::new(RefCell::new(Quiet))));
        let put = |log: &Log, n: usize, text: &str| log.put_item("w1:p1", &format!("i{n}"), None, true, None, &json!({"kind": "text", "text": text})).unwrap();
        put(&machine.log, 0, "old");
        let held = machine.log.head().unwrap();
        (1..=40).for_each(|n| put(&machine.log, n, "old"));
        let mut client = Client::new(UnixStream::pair().unwrap().0);
        let mut ask = |machine: &mut Machine, request: Value| {
            client.request(machine, &request).unwrap();
            String::from_utf8(std::mem::take(&mut client.write)).unwrap().lines().map(|line| serde_json::from_str(line).unwrap()).collect::<Vec<Value>>()
        };
        let first = ask(&mut machine, json!({"op": "watch", "session": "w1:p1", "since": held, "batch": true}));
        put(&machine.log, 30, "new");
        let second = ask(&mut machine, json!({"op": "more", "session": "w1:p1"}));
        let last = ask(&mut machine, json!({"op": "more", "session": "w1:p1", "all": true}));
        let after = ask(&mut machine, json!({"op": "more", "session": "w1:p1"}));
        std::fs::remove_dir_all(&dir).unwrap();
        let ids = |lines: &[Value]| lines.iter().filter_map(|line| line["id"].as_str().map(str::to_string)).collect::<Vec<_>>();
        let newest_first = |from: usize, to: usize| (from..=to).rev().map(|n| format!("i{n}")).collect::<Vec<_>>();
        assert_eq!((ids(&first), &first.last().unwrap()["t"]), (newest_first(31, 40), &json!("more")));
        assert_eq!((ids(&second), &second.last().unwrap()["t"]), (newest_first(11, 30), &json!("more")));
        assert_eq!(second[0]["entry"]["text"], "new");
        assert_eq!((ids(&last), &last.last().unwrap()["t"]), (newest_first(1, 10), &json!("synced")));
        assert!(after.is_empty());
    }

    #[test]
    fn a_message_asked_again_is_played_once_by_this_follower_and_the_next() {
        let dir = std::env::temp_dir().join(format!("sesh-again-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let panes = [json!({"pane_id": "w1:p1", "agent": "codex", "agent_status": "idle"})];
        let played = Arc::new(Mutex::new(Vec::new()));
        let machine = |played: &Arc<Mutex<Vec<Input>>>| {
            let played = played.clone();
            Machine::new(Log::open(&dir.join("sessions.db")).unwrap(), Shared(Rc::new(RefCell::new(Quiet))))
                .with_hands(Arc::new(move || Box::new(Noted(played.clone()))))
        };
        let send = |machine: &mut Machine, request: &str| {
            let (reply, replies) = mpsc::channel();
            machine.act("w1:p1", json!({"op": "send", "id": "sent.1", "text": "hello", "request": request}), reply);
            assert_eq!(replies.recv_timeout(Duration::from_secs(5)).unwrap()["t"], "done");
        };
        let start = Instant::now();
        let mut older = machine(&played);
        older.tick(&panes, start).unwrap();
        send(&mut older, "r1");
        send(&mut older, "r1");
        send(&mut older, "r2");
        let mut newer = machine(&played);
        newer.tick(&panes, start + TICK).unwrap();
        send(&mut newer, "r1");
        std::fs::remove_dir_all(&dir).unwrap();
        assert_eq!(*played.lock().unwrap(), [Input::Prompt("hello".into())]);
    }

    #[test]
    fn a_message_whose_send_failed_is_dropped_for_its_device_to_take_back() {
        let dir = std::env::temp_dir().join(format!("sesh-failed-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let panes = [json!({"pane_id": "w1:p1", "agent": "codex", "agent_status": "idle"})];
        let mut machine = Machine::new(Log::open(&dir.join("sessions.db")).unwrap(), Shared(Rc::new(RefCell::new(Quiet))))
            .with_hands(Arc::new(|| Box::new(Broken)));
        let start = Instant::now();
        machine.tick(&panes, start).unwrap();
        let (reply, replies) = mpsc::channel();
        machine.act("w1:p1", json!({"op": "send", "id": "sent.1", "text": "hello"}), reply);
        assert_eq!(machine.log.last("w1:p1", 10).unwrap()[0]["entry"]["state"], "sent");
        assert_eq!(replies.recv_timeout(Duration::from_secs(5)).unwrap()["t"], "error");
        machine.tick(&panes, start + TICK).unwrap();
        let items = machine.log.last("w1:p1", 10).unwrap();
        std::fs::remove_dir_all(&dir).unwrap();
        assert_eq!(items, Vec::<Value>::new());
    }

    #[test]
    fn a_session_an_earlier_follower_left_running_ends_once_no_agent_runs_it() {
        let dir = std::env::temp_dir().join(format!("sesh-left-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let log = Log::open(&dir.join("sessions.db")).unwrap();
        for key in ["w1:p1", "w1:p2"] {
            log.put_session(key, &json!({"agent": "codex", "state": "done"})).unwrap();
        }
        let panes = [json!({"pane_id": "w1:p1", "agent": "codex", "agent_status": "idle"}), json!({"pane_id": "w1:p2"})];
        let mut machine = Machine::new(log, Shared(Rc::new(RefCell::new(Quiet))));
        let start = Instant::now();
        machine.tick(&panes, start).unwrap();
        let early = machine.log.session("w1:p2").unwrap().unwrap()["state"].clone();
        machine.tick(&panes, start + GONE_AFTER + TICK).unwrap();
        let state = |key| machine.log.session(key).unwrap().unwrap()["state"].clone();
        let (running, left) = (state("w1:p1"), state("w1:p2"));
        std::fs::remove_dir_all(&dir).unwrap();
        assert_eq!((early, running, left), (json!("done"), json!("idle"), json!("ended")));
    }

    #[test]
    fn a_pane_another_agent_takes_over_starts_a_fresh_log() {
        let dir = std::env::temp_dir().join(format!("sesh-reused-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let pane = |name: &str, said: &str| {
            let transcript = dir.join(format!("{name}.jsonl"));
            let line = json!({"type": "user", "timestamp": "2026-10-09T10:00:00Z", "origin": {"kind": "human"}, "message": {"role": "user", "content": said}});
            std::fs::write(&transcript, format!("{line}\n")).unwrap();
            [json!({"pane_id": "w1:p1", "agent": "claude", "agent_status": "idle", "name": name,
                "agent_session": {"kind": "path", "value": transcript.to_str().unwrap()}})]
        };
        let mut machine = Machine::new(Log::open(&dir.join("sessions.db")).unwrap(), Shared(Rc::new(RefCell::new(Quiet))));
        let start = Instant::now();
        machine.tick(&pane("old-claude", "old task"), start).unwrap();
        machine.tick(&pane("new-claude", "new task"), start + TICK).unwrap();
        let texts: Vec<Value> = machine.log.last("w1:p1", 10).unwrap().iter().map(|item| item["entry"]["text"].clone()).collect();
        let summary = machine.log.session("w1:p1").unwrap().unwrap();
        std::fs::remove_dir_all(&dir).unwrap();
        assert_eq!(texts, ["new task"]);
        assert_eq!(summary["name"], "new-claude");
    }

    #[test]
    fn a_new_helper_puts_back_an_entry_an_older_one_lost_in_its_place() {
        let dir = std::env::temp_dir().join(format!("sesh-audit-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let transcript = dir.join("claude.jsonl");
        let line = |kind: &str, content: Value| json!({"type": kind, "timestamp": "2026-12-07T23:18:14Z", "origin": {"kind": "human"}, "message": {"role": kind, "content": content}});
        let lines = [
            line("user", json!("first question")),
            line("assistant", json!([{"type": "text", "text": "first answer"}])),
            line("user", json!("second question")),
            line("assistant", json!([{"type": "text", "text": "second answer"}])),
        ];
        std::fs::write(&transcript, lines.iter().map(|line| format!("{line}\n")).collect::<String>()).unwrap();
        let panes = [json!({"pane_id": "w1:p1", "agent": "claude", "agent_status": "idle",
            "agent_session": {"kind": "path", "value": transcript.to_str().unwrap()}})];
        let texts = |log: &Log| -> Vec<Value> { log.last("w1:p1", 10).unwrap().iter().map(|item| item["entry"]["text"].clone()).collect() };
        let log = Log::open(&dir.join("sessions.db")).unwrap();
        let mut older = Machine::new(log, Shared(Rc::new(RefCell::new(Quiet))));
        older.tick(&panes, Instant::now()).unwrap();
        let lost = older.log.last("w1:p1", 10).unwrap()[2]["entry"]["id"].as_str().unwrap().to_string();
        older.log.change("w1:p1", Change::Forget(lost)).unwrap();
        let mut summary = older.log.session("w1:p1").unwrap().unwrap();
        summary["audited"] = "an older helper".into();
        older.log.put_session("w1:p1", &summary).unwrap();
        let broken = texts(&older.log);
        drop(older);
        let mut newer = Machine::new(Log::open(&dir.join("sessions.db")).unwrap(), Shared(Rc::new(RefCell::new(Quiet))));
        let start = Instant::now();
        for tick in 0..50 {
            newer.tick(&panes, start + TICK * tick).unwrap();
            std::thread::sleep(Duration::from_millis(20));
        }
        let repaired = texts(&newer.log);
        std::fs::remove_dir_all(&dir).unwrap();
        assert_eq!(broken, ["first question", "first answer", "second answer"]);
        assert_eq!(repaired, ["first question", "first answer", "second question", "second answer"]);
    }

    #[test]
    fn a_slow_act_holds_up_neither_the_log_nor_the_acts_order() {
        let dir = std::env::temp_dir().join(format!("sesh-act-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let transcript = dir.join("t.jsonl");
        let say = |text: &str| {
            let line = json!({"type": "user", "timestamp": "2026-10-09T10:00:00Z", "origin": {"kind": "human"}, "message": {"role": "user", "content": text}});
            let mut file = OpenOptions::new().create(true).append(true).open(&transcript).unwrap();
            writeln!(file, "{line}").unwrap();
        };
        say("first");
        let panes = [json!({"pane_id": "w1:p1", "agent": "claude", "agent_status": "idle",
            "agent_session": {"kind": "path", "value": transcript.to_str().unwrap()}})];
        let played = Arc::new(Mutex::new(Vec::new()));
        let hands = played.clone();
        let mut machine = Machine::new(Log::open(&dir.join("sessions.db")).unwrap(), Shared(Rc::new(RefCell::new(Quiet))))
            .with_hands(Arc::new(move || Box::new(Slow(hands.clone()))));
        let start = Instant::now();
        machine.tick(&panes, start).unwrap();
        let seen = machine.log.head().unwrap();

        let (reply, replies) = mpsc::channel();
        machine.act("w1:p1", json!({"op": "keys", "keys": ["esc"]}), reply.clone());
        machine.act("w1:p1", json!({"op": "send", "text": "second"}), reply);
        say("second");
        machine.tick(&panes, start + TICK).unwrap();
        let items = machine.log.items_since("w1:p1", seen).unwrap();
        assert!(items.iter().any(|item| item["entry"]["text"] == "second"), "{items:?}");
        assert!(replies.try_recv().is_err(), "the act finished before the log moved on");

        let ops: Vec<Value> = (0..2).map(|_| replies.recv_timeout(Duration::from_secs(5)).unwrap()["op"].clone()).collect();
        std::fs::remove_dir_all(&dir).unwrap();
        assert_eq!(ops, ["keys", "send"]);
        assert_eq!(*played.lock().unwrap(), [Input::Keys(vec!["esc".into()]), Input::Prompt("second".into())]);
    }
}
