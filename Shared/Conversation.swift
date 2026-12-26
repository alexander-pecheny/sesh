import SwiftUI

/// One Agent session as chat, shown from its Session log.
@MainActor
final class Conversation: ObservableObject {
    private static let page = 50

    private var log = SessionLog()
    @Published private(set) var rows: [SessionLog.Row] = []
    @Published private(set) var results: [String: SessionLog.Entry] = [:]
    @Published private(set) var todo: SessionLog.Entry?
    /// Messages waiting to be taken: held by Sesh, handed to the Agent, or lost (ADR 0015).
    @Published private(set) var queued: [SessionLog.Entry] = []
    @Published private(set) var permissions: [SessionLog.Permission] = []
    /// The status line on the Agent's screen.
    @Published private(set) var status = ""

    /// The row an entry is drawn in: the screen item's it took over, else its own.
    func rowKey(_ id: String) -> String { log.rowKey(id) }

    /// What the Agent left running in the background, a command or a subagent.
    @Published private(set) var background: [SessionLog.Background] = []

    /// The entry of the tool call that started `call`, if it is loaded.
    func entry(forCall call: String) -> String? {
        rows.lazy.flatMap(\.entries).map(\.id).first { $0.hasSuffix(".call.\(call)") }
    }
    @Published private(set) var state = ""
    @Published private(set) var agent: Agent?
    /// The model the Agent last showed as in effect, known once its menu has been read or a pick made.
    @Published private(set) var model: String?
    /// Whether entries older than the first one shown can still be fetched.
    @Published private(set) var earlier = false
    @Published var problem: String?
    /// An image from a message, open on the whole screen.
    @Published var viewing: PlatformImage?
    /// The cards and thoughts the reader opened. Kept here, not in the rows, which the list
    /// rebuilds as the Agent works.
    @Published var opened: Set<String> = [] { didSet { scroll.hold() } }

    /// Keyed by the row, which a live item's entry keeps when the Transcript replaces it.
    func isOpen(_ id: String) -> Binding<Bool> {
        let key = rowKey(id)
        return Binding { [weak self] in self?.opened.contains(key) == true } set: { [weak self] open in
            if open { self?.opened.insert(key) } else { self?.opened.remove(key) }
        }
    }

    /// What the user has picked and typed in a question card, until it is sent.
    struct Answer: Codable, Equatable {
        var picked: [Int: Set<String>] = [:]
        var typed: [Int: String] = [:]
    }

    private var answers: [String: Answer] = [:]
    /// Reads and writes unsent text by key across restarts; nil where nothing keeps it.
    var drafts: (read: (String) -> String, write: (String, String) -> Void)?

    func draftAnswer(for entry: String) -> Answer {
        if let answer = answers[entry] { return answer }
        let text = drafts?.read("answer.\(entry)") ?? ""
        return (try? JSONDecoder().decode(Answer.self, from: Data(text.utf8))) ?? Answer()
    }

    func saveDraftAnswer(_ answer: Answer, for entry: String) {
        answers[entry] = answer
        let data = answer == Answer() ? nil : try? JSONEncoder().encode(answer)
        drafts?.write("answer.\(entry)", data.map { String(decoding: $0, as: UTF8.self) } ?? "")
    }

    /// Where the entries come from: a live pane, or a Transcript copy in a Vault when the
    /// Agent session's machine is off.
    enum Source: Equatable {
        case pane(String)
        case file(path: String, agent: Agent)
    }

    let source: Source
    /// Opens a file the Agent named, relative paths taken from the Agent's folder; nil where
    /// there is nowhere to open it.
    var openPath: ((String) -> Void)?
    /// Whether the Agent that refused a message has stopped, which the Library then shows as ended.
    var stoppedAfterRefusal: (() async -> Bool)?
    /// The repository the Agent works in, for linking `#213` to its pull request.
    @Published var repo: Repo?
    /// The pull request links the Agent printed, by number, which `#213` prefers to `repo`.
    @Published private(set) var pulls: [String: URL] = [:]
    /// The Vault's rules for linking text such as `SRCH-9049`.
    @Published var links: [LinkRule] = []
    /// Keeps one entry as a Bookmark; nil where there is no Journal to keep it in.
    var bookmark: ((SessionLog.Entry) -> Void)?
    var unbookmark: ((SessionLog.Entry) -> Void)?
    /// The items a Journal Entry links to, as a Bookmark does.
    @Published var bookmarked: Set<String> = []
    var copyLink: ((SessionLog.Entry) -> Void)?
    /// The row Find stands on, marked until Find closes.
    @Published var found: String? { didSet { if let found, found != oldValue { scroll.reveal(found) } } }
    /// What is typed and not sent; it outlives the view, which goes with every switch of Task.
    let outbox = Outbox()
    var draft: String {
        get { outbox.text }
        set { outbox.text = newValue }
    }
    var saveDraft: ((String) -> Void)? {
        get { outbox.save }
        set { outbox.save = newValue }
    }
    /// Where the reader is in the chat, kept while the app runs.
    let scroll = ChatScroll()
    /// The entry a link or a search result asked to see, scrolled to and marked.
    /// The item a link pointed at, highlighted until it fades three seconds later.
    @Published var focus: String? {
        didSet {
            guard let focus, focus != oldValue else { return }
            if let row = rows.first(where: { $0.contains(focus) }) { scroll.reveal(row.id) }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(3))
                if self?.focus == focus { self?.focus = nil }
            }
        }
    }
    /// Opens the Transcript of the subagent a tool call started, given the call's id.
    var openSubagent: ((_ call: String, _ title: String) -> Void)?
    /// The Transcript the helper is reading now.
    private(set) var transcript: String?
    /// Whether the helper has sent the first batch of entries.
    @Published private(set) var loaded = false
    /// Whether the follower is still catching up after an attach, as after a long time away.
    @Published private(set) var syncing = false
    /// How long the last catch-up took, from asking the follower to its `synced`.
    @Published private(set) var syncTime: Duration?
    private var syncStart: ContinuousClock.Instant?
    private var drawn = false
    private var hellos = 0
    /// A follower from before `synced` never says it; it would have said it right after its hello.
    private static let syncedWait = Duration.seconds(3)
    private var opening: [CheckedContinuation<Void, Never>] = []
    private(set) weak var runner: Runner?
    private var loading = false
    private var expanded: Set<String> = []
    private var images: [String: PlatformImage] = [:]

    init(source: Source, agent: Agent?, runner: Runner?) {
        self.source = source
        self.agent = agent
        self.runner = runner
        scroll.page = { [weak self] in
            guard let self, !rows.isEmpty, !log.filling else { return }
            Task { await self.loadEarlier() }
        }
    }

    convenience init(pane: String, agent: Agent?, runner: Runner?) {
        self.init(source: .pane(pane), agent: agent, runner: runner)
    }

    /// The live pane, which only a running Agent session has.
    var pane: String? { if case .pane(let pane) = source { pane } else { nil } }

    private var target: String {
        switch source {
        case .pane(let pane): quote(pane)
        case .file(let path, let agent): "--file \(shellPath(path)) --agent \(agent.rawValue)"
        }
    }

    private var following: Task<Void, Never>?
    private var lettingGo: Task<Void, Never>?
    private var viewers = 0
    /// How many of the viewers are on screen, rather than keeping it caught up for later.
    private var screens = 0
    private var follows = 0
    /// How long a stream goes on after its screen closes, so coming back finds it caught up
    /// instead of starting a new stream, which takes a second over a pipe.
    private static let linger = Duration.seconds(600)
    /// Hidden Conversations still following, longest hidden first. Each stream's process
    /// takes about 2.5 MB, so the cap keeps them under 100 MB.
    private static var lingering: [Conversation] = []
    private static let lingeringMax = 30

    func shown(onScreen: Bool = true) {
        viewers += 1
        if onScreen {
            screens += 1
            if following != nil, let pane { runner?.follower.hurry(pane) }
        }
        lettingGo?.cancel()
        lettingGo = nil
        Self.lingering.removeAll { $0 === self }
        guard following == nil else { return }
        follows += 1
        let mine = follows
        following = Task {
            await follow()
            if follows == mine { following = nil }
        }
    }

    func hidden(onScreen: Bool = true) {
        viewers -= 1
        if onScreen { screens -= 1 }
        guard viewers == 0, following != nil else { return }
        Self.lingering.append(self)
        if Self.lingering.count > Self.lingeringMax { Self.lingering.removeFirst().unfollow() }
        lettingGo = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.linger)
            guard !Task.isCancelled else { return }
            self?.unfollow()
        }
    }

    func unfollow() {
        following?.cancel()
        following = nil
        lettingGo?.cancel()
        lettingGo = nil
        Self.lingering.removeAll { $0 === self }
    }

    /// Follows until stopped, the pane's Session log (ADR 0010) or a Transcript
    /// file, going on after a drop from the last item or cursor held.
    func follow() async {
        // The helper follows only a pane that runs an Agent, and a starting one does not yet.
        while starting, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(200)) }
        guard let follower = runner?.follower else { return }
        let line: (String) -> Void = { [weak self] in self?.receive($0) }
        let problem: (String) -> Void = { [weak self] in self?.problem = $0 }
        switch source {
        case .pane(let pane):
            let attaching = { [weak self] in
                guard let self else { return }
                log.attach()
                syncing = true
                syncStart = .now
                drawn = false
            }
            await follower.watch(pane, from: { [weak self] in self?.log.seq ?? 0 },
                                 onScreen: { [weak self] in self.map { $0.screens > 0 } ?? false }, attaching: attaching, line: line, problem: problem)
        case .file(let path, let agent):
            await follower.follow(file: path, agent: agent, from: { [weak self] in self?.log.cursor }, line: line, problem: problem)
        }
    }

    /// Takes one line the helper printed. Lines that arrive together, as the opening batch
    /// does, are shown in one go.
    func receive(_ line: String) {
        log.feed(line)
        guard !publishing else { return }
        publishing = true
        DispatchQueue.main.async { [weak self] in self?.publish() }
    }

    private var publishing = false
    private var savedSeq = 0

    /// Everything said and run so far, oldest first, with each command's output.
    var said: [String] {
        rows.flatMap(\.entries).flatMap { [$0.text, $0.command, $0.file, results[$0.id]?.text] }.compactMap(\.self)
    }

    private func notePulls() {
        var found = pulls
        for entry in log.rows.flatMap(\.entries) + log.results.values {
            for text in [entry.text, entry.command, entry.summary].compactMap(\.self) where text.contains("/pull") || text.contains("merge_requests") {
                found.merge(PathLinks.pulls(in: text)) { $1 }
            }
        }
        if found != pulls { pulls = found }
    }

    private func publish() {
        publishing = false
        // Rows already on screen take a catch-up once its newest items are in, and the rest as they come.
        if !(log.syncing && loaded) || log.filling {
            if rows != log.rows || results != log.results {
                notePulls()
                logDrawing()
            }
            if rows != log.rows { rows = log.rows }
            if results != log.results { results = log.results }
        }
        if todo != log.todo { todo = log.todo }
        if queued != log.queued { queued = log.queued }
        if permissions != log.permissions { permissions = log.permissions }
        if background != log.background { background = log.background }
        if status != log.status { status = log.status }
        if earlier != log.earlier { earlier = log.earlier }
        if syncing != log.syncing {
            syncing = log.syncing
            if !syncing, let syncStart {
                let took = ContinuousClock.now - syncStart
                syncTime = took
                FollowerLink.log.notice("\(self.pane ?? "", privacy: .public) synced in \(took, privacy: .public)")
            }
        }
        if hellos != log.hellos {
            hellos = log.hellos
            let hello = hellos
            Task { [weak self] in
                try? await Task.sleep(for: Self.syncedWait)
                guard let self, log.hellos == hello, log.syncing else { return }
                log.syncing = false
                publish()
            }
        }
        if loaded != log.loaded {
            loaded = log.loaded
            opening.forEach { $0.resume() }
            opening = []
        }
        transcript = log.transcript ?? transcript
        if let named = log.agent.flatMap(Agent.init), named != agent { agent = named }
        if let failed = log.problem {
            problem = failed
            log.problem = nil
        }
        if state != log.state { state = log.state }
        if log.seq != savedSeq {
            savedSeq = log.seq
            saveCache()
        }
    }

    /// Notes when the first rows of a catch-up reach the screen, a turn of the main loop after they are set.
    private func logDrawing() {
        guard !drawn, let syncStart, let pane else { return }
        drawn = true
        let set = ContinuousClock.now
        DispatchQueue.main.async {
            FollowerLink.log.notice("\(pane, privacy: .public) rows set \(set - syncStart, privacy: .public) after asking, drawn in \(ContinuousClock.now - set, privacy: .public)")
        }
    }

    /// Where this session's last items are kept on the device, so opening it shows them at
    /// once and asks the follower only for what changed since.
    var cache: URL? {
        didSet { loadCache() }
    }

    /// Each follower keeps a log of its own, numbered and ordered its own way, so a cache is
    /// good only with the follower that wrote it, whichever helper build ran it.
    private struct Cache: Codable {
        let seq: Int
        let items: [SessionLog.Item]
        var follower: String?
    }
    private static let kept = 80
    private var saving = false

    private func loadCache() {
        guard let cache, let data = try? Data(contentsOf: cache),
              let kept = try? JSONDecoder().decode(Cache.self, from: data), kept.follower == Helper.follower else { return }
        log.restore(kept.items, seq: kept.seq)
        savedSeq = kept.seq
        publish()
    }

    /// Written a second after the last change, not on every screen update.
    private func saveCache() {
        guard let cache, !saving else { return }
        saving = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            saving = false
            guard let data = try? JSONEncoder().encode(Cache(seq: log.seq, items: log.kept(Self.kept), follower: Helper.follower)) else { return }
            try? FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: cache, options: .atomic)
        }
    }

    /// Pages back until `id` is loaded, then shows it. An id the Transcript no longer has
    /// leaves the Conversation at its oldest entry.
    func reveal(_ id: String) async {
        if !loaded { await withCheckedContinuation { opening.append($0) } }
        while !rows.contains(where: { $0.contains(id) }), earlier {
            let count = rows.count
            await loadEarlier()
            if rows.count == count { break }
        }
        focus = rows.contains(where: { $0.contains(id) }) ? id : rows.lazy.flatMap(\.entries).first?.id
    }

    /// The id of the nearest row holding `query` above `row`, or below it when not `up`, starting
    /// from the end with no row. Going up loads earlier pages until one holds it or none is left.
    func find(_ query: String, from row: String?, up: Bool) async -> String? {
        let holds = { (row: SessionLog.Row) in
            row.entries.contains { entry in
                [entry.text ?? entry.summary, entry.command, entry.file].contains { $0?.localizedCaseInsensitiveContains(query) == true }
            }
        }
        func start() -> Int? { row.flatMap { id in rows.firstIndex { $0.id == id } } }
        guard up else {
            let after = start().map { $0 + 1 } ?? rows.count
            return rows[after...].first(where: holds)?.id
        }
        while true {
            if let hit = rows[..<(start() ?? rows.count)].last(where: holds) { return hit.id }
            let count = rows.count
            await loadEarlier()
            if rows.count == count { return nil }
        }
    }

    /// Fetches the page of entries before the first one shown and puts it above.
    func loadEarlier() async {
        guard earlier, !loading, let runner else { return }
        guard log.first != nil else {
            log.earlier = false
            return publish()
        }
        loading = true
        defer { loading = false }
        for _ in 0..<60 where log.filling { try? await Task.sleep(for: .milliseconds(50)) }
        guard let first = log.first else { return }
        let ran = switch source {
        case .pane(let pane): await runner.follower.page(pane, before: first.ord, limit: Self.page)
        case .file: await runner.run("\(Helper.path) history \(target) --before \(quote(first.entry.id)) --last \(Self.page)")
        }
        if ran.ok { log.page(ran.out) } else { log.earlier = false }
        publish()
        saveCache()
    }

    // MARK: Talking to the Agent

    private var follower: FollowerLink? { runner?.follower }

    /// While the Agent starts up, which can take seconds, messages wait on this device.
    @Published var starting = false

    /// Shows the message at once and sends it under its own id, which the follower's item for it
    /// keeps (ADR 0015); a failed one goes, and its text is the problem's to give back.
    func send(_ text: String, id: String = SessionLog.sent + UUID().uuidString) async -> String? {
        guard let pane else { return "This Agent session is not running, so it cannot take a message." }
        log.send(id, text: text, held: starting)
        publish()
        guard !starting, let failed = await follower?.send(text, id: id, to: pane) else { return nil }
        _ = log.drop(id)
        publish()
        return failed
    }

    /// The button stops the Agent only for an empty box, never while a message is on its way.
    var stops: Bool { state == "working" && outbox.empty && outbox.sending == 0 }

    /// While the Agent works, a written message queues and an empty box stops the Agent.
    func sendOrStop() async {
        if stops { await stop() } else { await sendDraft() }
    }

    /// The message shows at once and the box empties; a failed one comes back into the box.
    func sendDraft() async {
        let text = outbox.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        outbox.text = ""
        // Whoever sends wants to see the reply, wherever they had scrolled.
        scroll.jump()
        await deliver(text) { await send(text) }
    }

    /// Sends a message the Agent did not take again, under its own id.
    func resend(_ message: SessionLog.Entry) async {
        await deliver(message.text ?? "") { await send(message.text ?? "", id: message.id) }
    }

    /// A message goes back into the box, ahead of anything typed since.
    func takeBack(_ text: String) {
        draft = draft.isEmpty ? text : text + "\n\n" + draft
    }

    private func deliver(_ text: String, _ send: () async -> String?) async {
        outbox.sending += 1
        if let failed = await send() {
            takeBack(text)
            if await stoppedAfterRefusal?() != true { problem = failed }
        }
        outbox.sending -= 1
    }

    /// Sends what was written while the Agent started, once it has.
    func sendQueued() async {
        guard let pane, !starting else { return }
        for message in queued where log.isLocal(message.id) {
            let text = message.text ?? ""
            log.send(message.id, text: text)
            publish()
            if let failed = await follower?.send(text, id: message.id, to: pane) {
                problem = failed
                log.send(message.id, text: text, held: true)
                publish()
            }
        }
    }

    /// Whether a message is held on this device, as one written while the Agent starts.
    func isLocal(_ message: SessionLog.Entry) -> Bool { log.isLocal(message.id) }

    /// Takes a waiting message back, for the input box; nil if the Agent has it already.
    func unqueue(_ message: SessionLog.Entry) async -> String? {
        if !log.isLocal(message.id), let pane, let failed = await follower?.unqueue(message.id, in: pane) {
            problem = failed
            return nil
        }
        defer { publish() }
        return log.drop(message.id)
    }

    /// Stops the Agent's turn so that it reads the queue at once. Claude does that itself for a
    /// message it holds, on ctrl+enter, so the message lands once; otherwise the follower sends
    /// the queue once the Agent has stopped.
    func interrupt() async {
        guard let pane else { return }
        if agent == .claude, queued.contains(where: { $0.state == "handed" }) {
            problem = await follower?.keys(["ctrl+enter"], to: pane)
            return
        }
        await stop()
    }

    /// The permissions and questions answered, so a click and a key press for the same card send
    /// one answer; a failed answer can be given again.
    @Published private(set) var answered: Set<String> = []

    private func once(_ id: String, _ send: (String) async -> String?) async -> String? {
        guard let pane, answered.insert(id).inserted else { return nil }
        let failed = await send(pane)
        if failed != nil { answered.remove(id) }
        return failed
    }

    /// Picks a choice in a menu read off the Agent's screen.
    func choose(_ choice: SessionLog.Permission.Choice, in permission: SessionLog.Permission) async {
        guard !answered.contains(permission.id) else { return }
        problem = await once(permission.id) { await follower?.keys(choice.key.split(separator: " ").map(String.init), to: $0) }
    }

    /// Hands the queue to the Agent at once; Claude takes a message mid-turn, or while it
    /// waits on background work, and reads it at its next step.
    func sendNow() async {
        guard let pane else { return }
        problem = await follower?.hand(pane)
    }

    func stop() async {
        guard let pane else { return }
        problem = await follower?.keys(["esc"], to: pane)
    }

    /// One answer per question, in order: the labels picked, and any text typed instead.
    func answer(_ answers: [(options: [String], text: String)], to question: String) async -> String? {
        let json = answers.map { answer -> [String: Any] in
            var object: [String: Any] = ["options": answer.options]
            if !answer.text.isEmpty { object["text"] = answer.text }
            return object
        }
        let data = (try? JSONSerialization.data(withJSONObject: json)) ?? Data("[]".utf8)
        let problem = await once(question) { await follower?.answer(String(decoding: data, as: UTF8.self), in: $0) }
        if problem == nil { saveDraftAnswer(Answer(), for: question) }
        return problem
    }

    func models() async -> Result<[AgentModel], FollowerLink.Problem> {
        // A fixture has no Host to ask, so it shows what Claude's menu offers.
        guard runner != nil else { return .success(Self.sampleModels) }
        guard let pane, let follower else { return .failure(.init("This chat has no Agent to ask.")) }
        let read = await follower.models(pane)
        if case .success(let models) = read, let current = models.first(where: \.current) { model = current.label }
        return read
    }

    private static let sampleModels = [
        AgentModel(label: "Default (recommended)", note: "Fable 5.2", current: true),
        AgentModel(label: "Opus 5.5", note: "For complex work and everyday tasks", current: false),
        AgentModel(label: "Sonnet 5.5", note: "Most efficient for simpler tasks", current: false),
        AgentModel(label: "Haiku 5.5", note: "Fastest for quick answers", current: false),
    ]

    func pick(model: AgentModel) async -> String? {
        guard runner != nil else { return nil }
        guard let pane else { return "This chat has no Agent to switch." }
        let problem = await follower?.pick(model: model.label, in: pane)
        if problem == nil { self.model = model.label }
        return problem
    }

    func loginLink() async -> URL? {
        guard let pane else { return nil }
        return await follower?.loginLink(pane)
    }

    func login(_ code: String, _ permission: SessionLog.Permission) async -> String? {
        await once(permission.id) { await follower?.login(code, in: $0) }
    }

    func permit(_ allow: Bool, _ permission: SessionLog.Permission) async {
        guard !answered.contains(permission.id) else { return }
        problem = await once(permission.id) { await follower?.permit(allow, in: $0) }
    }

    /// The helper cuts long output down; the whole entry is fetched the first time it is opened.
    func expand(_ result: SessionLog.Entry) async {
        guard result.truncated == true, let runner, expanded.insert(result.id).inserted else { return }
        let ran = await runner.run("\(Helper.path) entry \(target) \(quote(result.id))")
        guard ran.ok, let entry = try? JSONDecoder().decode(SessionLog.Entry.self, from: Data(ran.out.utf8)) else {
            expanded.remove(result.id)
            return
        }
        log.expand(entry)
        publish()
    }

    func image(_ path: String) async -> PlatformImage? {
        if let known = images[path] { return known }
        guard let runner else { return Self.sample }
        let image = await runner.read(path).flatMap(PlatformImage.init(data:))
        images[path] = image
        return image
    }

    func upload(_ data: Data, ext: String, progress: @escaping (Double) -> Void) async -> String? {
        await runner?.upload(data, ext: ext, progress: progress)
    }

    func link() async -> URL? {
        guard let pane else { return nil }
        return await runner?.claudeLink(for: pane)
    }

    #if os(iOS)
    /// What a fixture's images look like, since there is no Host to fetch them from.
    private static let sample = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 200)).image { context in
        let colours = [Catppuccin.Flavour.mocha(.mauve), Catppuccin.Flavour.mocha(.blue)].map { UIColor($0).cgColor }
        let gradient = CGGradient(colorsSpace: nil, colors: colours as CFArray, locations: nil)!
        context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 300, y: 200), options: [])
    }
    #else
    private static let sample: PlatformImage? = nil
    #endif
}
