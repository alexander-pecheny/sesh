import Foundation
import Network
import OSLog

/// A device's way to one machine's follower (ADR 0012): every session's summary, the Session
/// logs it watches, their earlier pages, and what the user sends an Agent. Each stream comes
/// back after a drop, from where it left off, and is refused if the helper speaks another
/// protocol.
@MainActor
final class FollowerLink {
    nonisolated static let `protocol` = 5
    /// Every stream's start, end and retry, and every catch-up, kept by the system for days:
    /// `log show --last 1d --predicate 'subsystem == "me.pecheny.sesh" AND category == "sync"'`.
    nonisolated static let log = Logger(subsystem: "me.pecheny.sesh", category: "sync")

    private unowned let machine: Runner
    private let pause: Duration
    private let online: () -> Bool

    /// Where the machine's streams can be written to, one stream carries every session's
    /// summary and each watched session's items too, so opening a session costs a line to
    /// the follower rather than a stream of its own.
    private var hub: Task<Void, Never>?
    private var ask: ((String) -> Void)?
    private var members = 0
    private var summaries: (online: (Bool) -> Void, line: (String) -> Void)?
    private var watchers: [String: Watcher] = [:]
    private var vaults: [String: VaultWatcher] = [:]
    /// The sessions waiting for a turn to catch up, `atOnce` at a time, so one that comes on
    /// screen never queues behind more than a few batches of the others.
    private var waiting: [String] = []
    private var catching: [String: CatchUp] = [:]
    /// The sessions the stream's own command asks for, which are answered before any summary.
    private var leading: Set<String> = []
    private static let atOnce = 4
    /// How long a turn may hold up the others.
    private static let patient = Duration.seconds(3)

    /// How far a session's catch-up has come, and what it has cost, for the log.
    private struct CatchUp {
        let asked = ContinuousClock.now
        var turns = 0, asking = false, slow = false
        var lines = 0, bytes = 0
        var first: Duration?, latest: Duration?
    }

    private struct VaultWatcher {
        let from: () -> Int
        let online: (Bool) -> Void
        let line: (String) -> Void
    }

    private struct Watcher {
        let from: () -> Int
        let onScreen: () -> Bool
        let attaching: () -> Void
        let line: (String) -> Void
        let problem: (String) -> Void
    }

    private struct Routed: Decodable {
        let session: String?
        let vault: String?
        let t: String
        let ms: Int?
    }

    init(_ machine: Runner, pause: Duration = .seconds(2), online: @escaping () -> Bool = Reachability.online) {
        self.machine = machine
        self.pause = pause
        self.online = online
        _ = online()
    }

    /// How many drops in a row, the network up, it takes before the user hears of them.
    nonisolated static let patience = 5

    /// Every session's summary, until the calling task is cancelled; `online` says whenever the
    /// follower starts or stops answering.
    func sessions(online: @escaping (Bool) -> Void, line: @escaping (String) -> Void) async {
        if machine.talks {
            summaries = (online, line)
            await member()
            summaries = nil
            return
        }
        await keep({ "\(Helper.path) attach --sessions" }, hello: { online(true) }, problem: { _ in }, line: line) { _ in
            online(false)
            return false
        }
    }

    /// One session's Session log, its items from the last number `seq` says is held.
    /// `attaching` is told each time, the first included, before the follower is asked again.
    /// One that is `onScreen` is asked for ahead of the others.
    func watch(_ session: String, from seq: @escaping () -> Int, onScreen: @escaping () -> Bool = { false }, attaching: @escaping () -> Void = {},
               line: @escaping (String) -> Void, problem: @escaping (String) -> Void) async {
        if machine.talks {
            watchers[session] = Watcher(from: seq, onScreen: onScreen, attaching: attaching, line: line, problem: problem)
            waiting.append(session)
            if onScreen() { hurry(session) } else { catchUpNext() }
            await member()
            watchers[session] = nil
            waiting.removeAll { $0 == session }
            catching[session] = nil
            catchUpNext()
            ask?(Self.request(["op": "unwatch", "session": session]))
            return
        }
        await keep({ "\(Helper.path) attach --watch \(quote(seq() > 0 ? "\(session):\(seq())" : session))" },
                   attaching: attaching, problem: problem, line: line) { ended in
            if ended.status > 0, !ended.lost, !ended.problem.isEmpty { problem(ended.problem) }
            return false
        }
    }

    /// The Vault in `folder`, its records after the number `seq` says is held, over the
    /// machine's one stream where it can be written to; `online` says whenever that stream
    /// starts or stops. Returns why it ended, nil once the calling task is cancelled.
    func vault(_ folder: String, from seq: @escaping () -> Int, online: @escaping (Bool) -> Void,
               line: @escaping (String) -> Void) async -> String? {
        guard machine.talks else {
            online(true)
            let ended = await machine.stream("\(Helper.path) vault follow \(folder) --since \(seq())", line: line)
            return ended.ok || Task.isCancelled ? nil : ended.problem
        }
        let watcher = VaultWatcher(from: seq, online: online, line: line)
        vaults[folder] = watcher
        if let ask {
            online(true)
            Self.follow(folder, with: watcher, over: ask)
        }
        await member()
        vaults[folder] = nil
        ask?(Self.request(["op": "unvault", "dir": folder]))
        return nil
    }

    /// A Transcript file's entries from `cursor`, read by the helper without the follower; it
    /// ends with the Agent session.
    func follow(file path: String, agent: Agent, from cursor: @escaping () -> String?, line: @escaping (String) -> Void,
                problem: @escaping (String) -> Void) async {
        let file = "\(Helper.path) follow --file \(shellPath(path)) --agent \(agent.rawValue)"
        await keep({ file + (cursor().map { " --since \(quote($0))" } ?? "") }, follower: false, problem: problem, line: line) { ended in
            if ended.status == 0 { problem("This Agent session has ended.") } else if ended.status > 0, !ended.lost { problem(ended.problem) }
            return ended.status >= 0 && !ended.lost
        }
    }

    func page(_ session: String, before ord: Int, limit: Int) async -> Ran {
        await machine.run("\(Helper.path) page \(quote(session)) --before \(ord) --limit \(limit)")
    }

    /// A message under the id the device gave it, which the follower's item for it keeps (ADR 0015).
    func send(_ text: String, id: String, to session: String) async -> String? { await ask("send", session, [id, text]) }
    /// Takes back a message the Agent was not given, or did not take.
    func unqueue(_ id: String, in session: String) async -> String? { await ask("unqueue", session, [id]) }
    /// Gives the queued messages to the Agent now.
    func hand(_ session: String) async -> String? { await ask("hand", session, []) }
    func keys(_ keys: [String], to session: String) async -> String? { await ask("keys", session, keys) }
    /// One answer per question, as JSON: the labels picked, and any text typed instead.
    func answer(_ answers: String, in session: String) async -> String? { await ask("answer", session, ["--json", answers]) }
    func permit(_ allow: Bool, in session: String) async -> String? { await ask("permit", session, [allow ? "allow" : "deny"]) }
    /// The link Claude in `pane` asks to be signed in at, after picking a Claude plan if it asks which way.
    func loginLink(_ pane: String) async -> URL? {
        guard await machine.prepare() == nil else { return nil }
        let ran = await machine.run("\(Helper.path) login \(quote(pane))")
        return ran.ok ? URL(string: ran.out.trimmingCharacters(in: .whitespacesAndNewlines)) : nil
    }
    /// The models the Agent in `pane` can switch to, read off its model menu.
    func models(_ pane: String) async -> Result<[AgentModel], Problem> {
        if let problem = await machine.prepare() { return .failure(Problem(problem)) }
        let ran = await machine.run("\(Helper.path) model \(quote(pane))")
        guard ran.ok else { return .failure(Problem(ran.problem)) }
        guard let models = try? JSONDecoder().decode([AgentModel].self, from: Data(ran.out.utf8)) else {
            return .failure(Problem("The Agent's models did not read as a list."))
        }
        return .success(models)
    }
    /// Switches the Agent in `pane` to a model.
    func pick(model label: String, in pane: String) async -> String? { await ask("model", pane, ["--pick", label]) }
    /// Signs Claude in with the code its sign-in page showed.
    func login(_ code: String, in pane: String) async -> String? { await ask("login", pane, ["--code", code]) }
    /// Interrupts the Agent and closes its pane.
    func stop(_ session: String) async -> String? { await ask("stop", session, []) }

    /// Starts `agent`, named `name`, in a fresh `pane`, and waits on the machine until it can take a
    /// prompt (ADR 0020). On failure the pane is closed, so no half-started Agent lingers, and the
    /// reason comes back.
    func start(_ agent: Agent, name: String, pane: String, resuming transcript: String? = nil,
               config: String? = nil, remote: Bool = true, bypass: Bool = true, code: Bool = false) async -> String? {
        var request: [String: Any] = ["op": "start", "session": pane, "name": name, "agent": agent.rawValue,
                                      "args": agent.args(name, resuming: transcript, remote: remote, bypass: bypass)]
        if let config, !config.isEmpty { request["config"] = config }
        if code { request["code"] = true }
        let ran = await ask(request)
        return ran.ok ? nil : ran.problem
    }

    /// Bytes of a request that still go on `ask`'s command line; a longer one goes through a file.
    private static let inline = 64 << 10

    /// A request the follower answers with one line, which `ask` prints.
    func ask(_ request: [String: Any]) async -> Ran {
        if let problem = await machine.prepare() { return Ran(status: 1, out: "", err: problem) }
        let text = Self.request(request)
        guard text.utf8.count > Self.inline else { return await machine.run("\(Helper.path) ask \(quote(text))") }
        let staged = ".sesh/request-\(UUID().uuidString.lowercased()).json"
        let put = await machine.put(Data(text.utf8), to: staged)
        return put.ok ? await machine.run("\(Helper.path) ask --file ~/\(staged)") : put
    }

    private func ask(_ op: String, _ session: String, _ args: [String]) async -> String? {
        if let problem = await machine.prepare() { return problem }
        let ran = await machine.run(([Helper.path, op] + ([session] + args).map(quote)).joined(separator: " "))
        return ran.ok ? nil : ran.problem
    }

    struct Problem: Error {
        let text: String
        init(_ text: String) { self.text = text }
    }

    private struct Said: Decodable {
        let t: String
        let `protocol`: Int?
        let message: String?

        /// Only the follower's own hello and error lines, found without decoding every item.
        init?(_ text: String) {
            guard text.contains(#""t":"hello""#) || text.contains(#""t":"error""#),
                  let said = try? JSONDecoder().decode(Self.self, from: Data(text.utf8)) else { return nil }
            self = said
        }
    }

    /// Holds the hub up until the calling task is cancelled.
    private func member() async {
        members += 1
        if hub == nil { hub = Task { await carry() } }
        while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
        members -= 1
        guard members == 0, let stopping = hub else { return }
        hub = nil
        stopping.cancel()
        await stopping.value
    }

    /// Asks at once for a session that came on screen, or for the rest of it, if it is not all here.
    func hurry(_ session: String) {
        Self.log.notice("\(session, privacy: .public) on screen, stream \(self.ask == nil ? "down" : "up", privacy: .public)")
        if waiting.contains(session) { catchUp(session) }
    }

    /// Gives the sessions their turns: each its newest items first, then each its next batch, and so on.
    private func catchUpNext() {
        while ask != nil, let next = waiting.first {
            let busy = catching.filter { $0.value.asking && !$0.value.slow }.keys
            guard busy.count < Self.atOnce, !busy.contains(where: { watchers[$0]?.onScreen() == true }) else { return }
            catchUp(next)
        }
    }

    /// A session's turn: the whole of what it lacks when on screen, else a batch of it.
    private func catchUp(_ session: String) {
        waiting.removeAll { $0 == session }
        guard let ask, let watcher = watchers[session] else { return }
        let whole = watcher.onScreen()
        var progress = catching[session] ?? CatchUp()
        progress.turns += 1
        (progress.asking, progress.slow) = (true, false)
        catching[session] = progress
        if progress.turns > 1 {
            ask(Self.request(["op": "more", "session": session, "all": whole]))
        } else {
            Self.log.notice("\(session, privacy: .public) asked for from \(watcher.from()), \(self.catching.count - 1) under way, \(self.waiting.count) waiting")
            watcher.attaching()
            if leading.remove(session) == nil {
                ask(Self.request(["op": "watch", "session": session, "since": watcher.from(), "batch": !whole]))
            }
        }
        Task { [weak self] in
            try? await Task.sleep(for: Self.patient)
            guard let self, let now = catching[session], now.asked == progress.asked, now.turns == progress.turns else { return }
            catching[session]?.slow = true
            catchUpNext()
        }
    }

    /// Counts a line of a session's catch-up, gives the next its turn after a batch, and logs
    /// where the time went once it is all here.
    private func note(_ routed: Routed, _ session: String, bytes: Int) {
        guard var progress = catching[session] else { return }
        let took = ContinuousClock.now - progress.asked
        progress.lines += 1
        progress.bytes += bytes
        progress.first = progress.first ?? took
        if ["opened", "latest", "synced"].contains(routed.t) { progress.latest = progress.latest ?? took }
        if routed.t == "more" { progress.asking = false }
        catching[session] = progress
        if routed.t == "more" {
            waiting.append(session)
            if watchers[session]?.onScreen() == true { catchUp(session) }
            catchUpNext()
        } else if routed.t == "synced", let first = progress.first, let latest = progress.latest {
            Self.log.notice("\(session, privacy: .public) caught up: first line \(first, privacy: .public), newest \(latest, privacy: .public), all \(took, privacy: .public) in \(progress.turns) turns, helper \(routed.ms ?? -1) ms, \(progress.lines) lines, \(progress.bytes) bytes")
            catching[session] = nil
            catchUpNext()
        }
    }

    /// The hub's stream, which asks again for every watched session each time it comes back.
    private func carry() async {
        await keep({ [weak self] in
            let shown = self?.watchers.filter { $0.value.onScreen() } ?? [:]
            self?.leading = Set(shown.keys)
            return "\(Helper.path) attach --sessions" + shown.map { " --watch \(quote("\($0):\($1.from())"))" }.sorted().joined()
        }, opened: { [weak self] ask in
            guard let self else { return }
            self.ask = ask
            catching = [:]
            waiting = watchers.keys.sorted()
            for session in leading where watchers[session] == nil { ask(Self.request(["op": "unwatch", "session": session])) }
            for (session, watcher) in watchers where watcher.onScreen() || leading.contains(session) { catchUp(session) }
            leading = []
            for (folder, watcher) in vaults { Self.follow(folder, with: watcher, over: ask) }
            catchUpNext()
        }, hello: { [weak self] in
            self?.summaries?.online(true)
            self?.vaults.values.forEach { $0.online(true) }
        },
        problem: { [weak self] problem in self?.watchers.values.forEach { $0.problem(problem) } },
        line: { [weak self] text in self?.route(text) }) { [weak self] ended in
            self?.ask = nil
            self?.summaries?.online(false)
            self?.vaults.values.forEach { $0.online(false) }
            if ended.status > 0, !ended.lost, !ended.problem.isEmpty { self?.watchers.values.forEach { $0.problem(ended.problem) } }
            return false
        }
    }

    private static func follow(_ folder: String, with watcher: VaultWatcher, over ask: (String) -> Void) {
        ask(request(["op": "vault", "dir": folder, "since": watcher.from()]))
    }

    private static func request(_ fields: [String: Any]) -> String {
        (try? JSONSerialization.data(withJSONObject: fields)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// The follower's hello goes to everyone; a line about one session or Vault to it alone.
    private func route(_ text: String) {
        if text.contains(#""vault":"#), let folder = (try? JSONDecoder().decode(Routed.self, from: Data(text.utf8)))?.vault {
            return vaults[folder]?.line(text) ?? ()
        }
        summaries?.line(text)
        if text.contains(#""t":"hello""#) { return watchers.values.forEach { $0.line(text) } }
        guard let routed = try? JSONDecoder().decode(Routed.self, from: Data(text.utf8)), let session = routed.session else { return }
        watchers[session]?.line(text)
        note(routed, session, bytes: text.utf8.count)
    }

    /// Runs `command` again after every drop until the calling task is cancelled or `ended`
    /// says the stream is over, waiting longer each time the machine did not answer. A drop
    /// becomes a problem only once it repeats `patience` times with the network up.
    private func keep(_ command: @escaping () -> String, follower: Bool = true,
                      opened: ((@escaping (String) -> Void) -> Void)? = nil, hello: @escaping () -> Void = {},
                      attaching: () -> Void = {}, problem: @escaping (String) -> Void, line: @escaping (String) -> Void,
                      ended: (Ran) -> Bool) async {
        var wait = pause, drops = 0, told = false
        while !Task.isCancelled {
            attaching()
            let dialled = ContinuousClock.now
            _ = await machine.prepare()
            Self.log.notice("\(self.machine.title, privacy: .public) prepared in \(ContinuousClock.now - dialled, privacy: .public)")
            var heard = false, refused = false, last = ContinuousClock.now
            let text = command(), carrier = machine.carrier ?? "local", started = ContinuousClock.now
            Self.log.notice("\(self.machine.title, privacy: .public) over \(carrier, privacy: .public): \(text, privacy: .public)")
            let heed: (String) -> Void = { text in
                guard !refused else { return }
                last = .now
                if !heard { Self.log.notice("\(self.machine.title, privacy: .public) first line after \(last - started, privacy: .public)") }
                heard = true
                if follower, let said = Said(text) {
                    if said.t == "error" { return problem(said.message ?? "The follower failed.") }
                    guard said.protocol == Self.protocol else {
                        refused = true
                        return problem(SessionLog.unknown(said.protocol ?? 0))
                    }
                    hello()
                }
                line(text)
            }
            let connected: (@escaping (String) -> Void) -> Void = { ask in
                Self.log.notice("\(self.machine.title, privacy: .public) connected after \(ContinuousClock.now - started, privacy: .public), starting the stream")
                opened?(ask)
            }
            let ran = if opened != nil { await machine.stream(text, opened: connected, line: heed) } else { await machine.stream(text, line: heed) }
            let lasted = ContinuousClock.now - started, said = heard ? "after output" : "before any output"
            Self.log.notice("\(self.machine.title, privacy: .public) stream ended \(said, privacy: .public) after \(lasted, privacy: .public), silent for \(ContinuousClock.now - last, privacy: .public), status \(ran.status): \(ran.err, privacy: .public)")
            drops = ran.lost ? (heard ? 1 : drops + 1) : 0
            if drops < Self.patience { told = false } else if !told, online() {
                told = true
                problem(ran.problem)
            }
            guard !Task.isCancelled, !refused, !ended(ran) else { return }
            wait = heard ? pause : min(wait * 2, pause * 4)
            Self.log.notice("\(self.machine.title, privacy: .public) stream retries in \(wait, privacy: .public)")
            try? await Task.sleep(for: wait)
        }
    }
}

/// Whether the device has a working network, as the system last said.
enum Reachability {
    private static let monitor = {
        let monitor = NWPathMonitor()
        monitor.start(queue: DispatchQueue(label: "me.pecheny.sesh.network"))
        return monitor
    }()

    static func online() -> Bool { monitor.currentPath.status == .satisfied }
}

/// A model Claude's `/model` menu offers, as the helper read it.
struct AgentModel: Decodable, Identifiable, Hashable {
    let label: String
    let note: String
    let current: Bool
    var id: String { label }
}
