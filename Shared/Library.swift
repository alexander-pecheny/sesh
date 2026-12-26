import Combine
import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Every Vault this Mac has opened, and what is open in each Task.
@MainActor
final class Library: ObservableObject {
    @Published private(set) var vaults: [Vault] = []
    @Published var selection: String? { didSet { visit(); keep(); markSeen() } }
    /// The open Tabs of each Task by its id; the Journal is never in here, as it never closes.
    @Published var tabs: [String: [TabItem]] = [:] { didSet { keep(); share(since: oldValue) } }
    @Published var current: [String: TabItem] = [:] { didSet { visit(); keep(); markSeen() } }
    /// The Tasks and Tabs shown lately, newest first, for ⌘K to offer before anything is typed.
    private(set) var visits: [Visit] = []
    /// Agent sessions being started, by Task, shown as Tabs until their Agent is ready.
    @Published var starting: [String: [Starting]] = [:]

    struct Starting: Identifiable, Hashable {
        let id = UUID()
        let agent: Agent
        let machine: String
    }

    /// A Task from its title alone, selected at once; its branch is named in the background.
    @discardableResult
    func newTask(_ title: String, in vault: Vault, parent: String?) -> Record {
        let task = Tree.newTask(title, parent: parent, in: vault)
        TaskActions.nameBranch(of: task, in: vault)
        selection = task.id
        return task
    }

    /// Opens the new session's Tab as soon as its pane exists; what the user writes before the
    /// Agent can take a prompt waits in its queue.
    func start(_ agent: Agent, for task: Record, on machine: Machine, repo: String? = nil, branch: String? = nil,
               remote: Bool? = nil, bypass: Bool? = nil, code: Bool? = nil, problem: @escaping (String) -> Void) {
        guard let vault = vault(of: task.id) else { return }
        let pending = Starting(agent: agent, machine: machine.title)
        starting[task.id, default: []].append(pending)
        Task {
            var shown: Record?
            let result = await TaskActions.startSession(agent, for: task, on: machine, repo: repo, branch: branch, remote: remote,
                                                              bypass: bypass, code: code, in: vault) { session in
                shown = session
                starting[task.id]?.removeAll { $0 == pending }
                launching.insert(session.id)
                open(.session(session.id), in: task.id)
            }
            starting[task.id]?.removeAll { $0 == pending }
            guard let shown else {
                if case .failure(let failure) = result { problem(failure.message) }
                return
            }
            launching.remove(shown.id)
            let conversation = conversations[shown.id]
            conversation?.starting = false
            switch result {
            case .success: await conversation?.sendQueued()
            case .failure(let failure):
                close(.session(shown.id), in: task.id)
                problem(failure.message)
            }
        }
    }

    /// Sessions whose pane exists but whose Agent cannot take a prompt yet.
    private var launching: Set<String> = []

    private struct Kept: Codable {
        var selection: String?
        var tabs: [String: [TabItem]]
        var current: [String: TabItem]
        var visits: [Visit]?
    }

    struct Visit: Codable, Hashable {
        let task: String
        let tab: TabItem
    }

    /// What was open survives a restart, Terminals included: their shells run in sesh-mux.
    private func keep() {
        let kept = Kept(selection: selection, tabs: tabs, current: current, visits: visits)
        UserDefaults.standard.set(try? JSONEncoder().encode(kept), forKey: "tabs")
    }

    private func visit() {
        guard let task = selection else { return }
        let here = Visit(task: task, tab: current[task] ?? .journal)
        guard here.tab.kept, visits.first != here else { return }
        visits = [here] + visits.filter { $0 != here }.prefix(30)
    }

    /// Puts each Task whose Tabs changed here on every device's strip.
    private func share(since old: [String: [TabItem]]) {
        for task in Set(old.keys).union(tabs.keys) where old[task] != tabs[task] {
            if let vault = vault(of: task) { Strip.keep(tabs[task] ?? [], of: task, in: vault) }
        }
    }

    private var following: [AnyCancellable] = []

    /// Shows the Tabs another device opened or closed; the one shown here stays unless it closed.
    private func follow(_ vault: Vault) {
        following.append(vault.$moved.compactMap { $0 }.filter { $0.done == true }.removeDuplicates().sink { [weak self, weak vault] moved in
            guard let self, let vault else { return }
            Task { await self.relocate(vault, to: moved) }
        })
        following.append(vault.$records.receive(on: DispatchQueue.main).sink { [weak self, weak vault] _ in
            guard let self, let vault else { return }
            let links = vault.settings.body.links ?? []
            for (id, conversation) in conversations where conversation.links != links && vault.records[id] != nil {
                conversation.links = links
            }
            let marks = bookmarks(in: vault)
            for (id, conversation) in conversations where vault.records[id] != nil && conversation.bookmarked != marks[id] ?? [] {
                conversation.bookmarked = marks[id] ?? []
            }
            sweep(vault)
            reopenNew(in: vault)
            for task in vault.all(.task).map(\.id) {
                let local = tabs[task] ?? []
                guard let shared = Strip.tabs(of: task, in: vault) else {
                    Strip.keep(local, of: task, in: vault)
                    continue
                }
                guard shared != local.filter(\.shared) else { continue }
                let merged = Strip.merge(shared, into: local)
                tabs[task] = merged
                if let shown = current[task], shown != .journal, !merged.contains(shown) { current[task] = merged.last ?? .journal }
            }
        })
    }

    private static let key = "vaults"
    /// Kept while the app runs, so switching Tabs neither loses the place nor refetches.
    private var conversations: [String: Conversation] = [:]

    /// Follows a Task's open sessions while it is shown, so switching to one finds it caught up.
    func prewatch(_ sessions: [String], in vault: Vault) async {
        var held: [Conversation] = []
        for id in sessions {
            guard let record = vault.records[id], showsPane(record), !Task.isCancelled else { continue }
            let conversation = await conversation(for: record)
            conversation.shown(onScreen: false)
            held.append(conversation)
        }
        while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
        held.forEach { $0.hidden(onScreen: false) }
    }

    /// The live pane while its machine has it; otherwise the Vault's copy of the last Transcript.
    func conversation(for session: Record) async -> Conversation {
        let pane = showsPane(session)
        if let known = conversations[session.id], known.pane == shownPane(of: session) { return known }
        conversations.removeValue(forKey: session.id)?.unfollow()
        let machine = TaskActions.machine(session.body.machine)
        let agent = session.body.agent.flatMap(Agent.init)
        let cache = Self.cache(of: session.id)
        let conversation: Conversation
        if !pane, let copy = copy(of: session), let agent, let vault = vault(of: session.id) {
            conversation = Conversation(source: .file(path: copy, agent: agent), agent: agent, runner: vault.machine)
        } else {
            conversation = Conversation(pane: session.body.pane ?? "", agent: agent, runner: machine)
            conversation.openPath = { [weak self, weak conversation] path in
                guard let self, let vault = self.vault(of: session.id), let current = vault.records[session.id] else { return }
                let wrote = (conversation?.rows ?? []).flatMap(\.entries).compactMap(\.file)
            Task { await TaskActions.open(path, from: current, wrote: wrote, named: conversation?.said ?? [], in: vault, library: self) }
            }
        }
        if let cached = conversations[session.id] { return cached }
        if case .pane = conversation.source { conversation.cache = cache }
        conversation.starting = launching.contains(session.id)
        conversation.bookmark = { [weak self] entry in self?.bookmark(entry, in: session.id) }
        conversation.unbookmark = { [weak self] entry in self?.unbookmark(entry, in: session.id) }
        conversation.bookmarked = vault(of: session.id).map { bookmarks(in: $0)[session.id] ?? [] } ?? []
        conversation.copyLink = { [weak self] entry in self?.copyLink(entry, in: session.id) }
        conversation.draft = drafts[session.id] ?? ""
        conversation.links = vault(of: session.id)?.settings.body.links ?? []
        conversation.saveDraft = { [weak self] text in self?.saveDraft(text, for: session.id) }
        conversation.drafts = ({ [weak self] key in self?.draft(for: "\(session.id).\(key)") ?? "" },
                               { [weak self] key, text in self?.saveDraft(text, for: "\(session.id).\(key)") })
        conversation.stoppedAfterRefusal = { [weak self] in await self?.stoppedAfterRefusal(session) ?? false }
        if let folder = session.body.path {
            Task { [weak conversation] in
                let remote = await machine.run("git -C \(quote(folder)) remote get-url origin")
                if remote.ok { conversation?.repo = Repo(remote: remote.out) }
            }
        }
        conversation.openSubagent = { [weak self, weak conversation] call, title in
            guard let self, let transcript = conversation?.transcript else { return }
            Task { await self.openSubagent(call, title: title, of: session, transcript: transcript) }
        }
        conversations[session.id] = conversation
        if let item = pendingFocus.removeValue(forKey: session.id) { Task { await conversation.reveal(item) } }
        return conversation
    }

    private static func cache(of session: String) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Sesh/conversations/\(session).json")
    }

    init() {
        vaults = Self.places.map(Vault.init)
        vaults.forEach { $0.start(); follow($0) }
        watchUnfiled()
        if let kept = UserDefaults.standard.data(forKey: "tabs").flatMap({ try? JSONDecoder().decode(Kept.self, from: $0) }) {
            (selection, tabs, current) = (kept.selection, kept.tabs.mapValues { $0.filter(\.kept) },
                                          kept.current.filter(\.value.kept))
            visits = kept.visits ?? []
        }
    }

    func add(_ place: Vault.Place) {
        guard !vaults.contains(where: { $0.name == place.name }) else { return }
        let vault = Vault(place)
        vaults.append(vault)
        vault.start()
        follow(vault)
        Self.store(vaults.map(\.place))
    }

    func remove(_ vault: Vault) {
        vault.forget()
        vaults.removeAll { $0 === vault }
        Self.store(vaults.map(\.place))
    }

    func vault(of task: String) -> Vault? { vaults.first { $0.records[task] != nil } }

    /// Follows a Vault to the Host its old one says it moved to, if this device reaches that Host.
    private func relocate(_ vault: Vault, to moved: Moved) async {
        guard let alias = moved.alias else { return }
        #if os(macOS)
        let here = Moved.resolved((await Machine.mac.run("ssh -G \(quote(alias))")).out, alias: alias)
        guard moved.reached(by: here) else {
            return vault.problem = "This Vault moved to \(moved.place), but \(alias) in this Mac's ssh config reaches another machine. "
                + "Point \(alias) at that Host, and Sesh follows the Vault there."
        }
        repoint(vault, to: .init(name: vault.name, alias: alias))
        #else
        guard let host = moved.host(among: Store.shared.hosts, name: \.name, address: \.address, user: \.user) else {
            return vault.problem = "This Vault moved to \(moved.place). Add that Host in Settings, and Sesh follows the Vault there."
        }
        repoint(vault, to: .init(name: vault.name, alias: alias, host: host.id))
        #endif
    }

    /// The same Vault, its copy here kept, followed on another Host from now on.
    func repoint(_ vault: Vault, to place: Vault.Place) {
        guard let index = vaults.firstIndex(where: { $0 === vault }), vault.place != place else { return }
        vault.stop()
        vault.copier.stop()
        if let config = TaskActions.claudeConfig(vault, on: vault.machine) {
            TaskActions.setClaudeConfig(Move.portable(config), vault, on: .named(place.alias))
        }
        let moved = Vault(place)
        vaults[index] = moved
        moved.start()
        follow(moved)
        Self.store(vaults.map(\.place))
    }

    static func store(_ places: [Vault.Place]) {
        UserDefaults.standard.set(try? JSONEncoder().encode(places), forKey: key)
    }

    static var places: [Vault.Place] {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode([Vault.Place].self, from: $0) } ?? []
    }

    // MARK: Unfiled

    typealias Unfiled = Panes.Unfiled
    typealias Mark = Panes.Mark

    /// What the machines' followers last said of every pane.
    @Published private(set) var panes = Panes()
    var unfiled: [String: [Unfiled]] { panes.unfiled }
    private var watching: Task<Void, Never>?
    private var followers: [String: Task<Void, Never>] = [:]

    /// Every machine an open Task's session runs on, wherever its Vault lives: a session on a
    /// machine nobody watches could never be seen to end.
    private var sessionMachines: [Machine] {
        let aliases = vaults.flatMap { vault in
            vault.all(.session).filter { $0.body.task.flatMap { vault.records[$0] }?.body.archived != true }.compactMap(\.body.machine)
        }
        return Set(aliases).sorted().map(TaskActions.machine)
    }

    /// Every session's summary, by machine and pane.
    private var summaries: [String: [String: Panes.Summary]] = [:]
    private var publishing = false

    /// Every Vault's Host and the Mac, each followed by one stream of session summaries.
    func watchUnfiled() {
        guard watching == nil else { return }
        watching = Task { [weak self] in
            while !Task.isCancelled, let self {
                let machines = Machine.here + self.vaults.compactMap { $0.place.alias == nil ? nil : $0.machine } + self.sessionMachines
                for machine in machines where self.followers[machine.id] == nil {
                    self.followers[machine.id] = Task { [weak self] in
                        await machine.follower.sessions { online in
                            if online {
                                self?.listed.insert(machine.id)
                                Task { await Agent.learn(on: machine) }
                            } else {
                                self?.listed.remove(machine.id)
                            }
                            self?.sync()
                        } line: { self?.summarize($0, on: machine.id) }
                    }
                }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func summarize(_ text: String, on machine: String) {
        guard let summary = Panes.summary(text), let pane = summary.session else { return }
        summaries[machine, default: [:]][pane] = summary
        // A working session's status line ticks every second; marks need no more than this.
        guard !publishing else { return }
        publishing = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.publishing = false
            self?.publish()
        }
    }

    /// The summaries as the marks, the Unfiled lists and the Tasks' order read them.
    private func publish() {
        let read = Panes(summaries, sessions: vaults.flatMap { $0.all(.session) })
        name(from: read)
        for (key, last) in read.last where active[key] != last { active[key] = last }
        if panes != read { panes = read }
        sync()
        markSeen()
    }

    /// Reloads each kept Conversation whose source no longer fits its session's Life: the pane
    /// while its Agent may run, else the Vault's copy. Resuming ends once the follower lists the
    /// Agent, or after a while, should it never come up.
    private func sync() {
        for (id, until) in resuming {
            guard let session = vault(of: id)?.records[id] else { continue }
            if case .running = panes.life(of: session, reachable: reachable(session), refused: refused[id]) { resuming[id] = nil }
            if until < .now { resuming[id] = nil }
        }
        for (id, conversation) in conversations {
            if let session = vault(of: id)?.records[id], conversation.pane != shownPane(of: session) { reload(id) }
        }
    }

    /// The pane a session's Chat follows; a restart in a new pane needs a new Chat.
    private func shownPane(of session: Record) -> String? { showsPane(session) ? session.body.pane ?? "" : nil }

    // MARK: Marks

    /// When each pane's Transcript last had a message, in milliseconds since 1970.
    @Published private(set) var active: [String: Double] = UserDefaults.standard.dictionary(forKey: "active") as? [String: Double] ?? [:] {
        didSet { UserDefaults.standard.set(active, forKey: "active") }
    }

    /// When a Task last changed: the last message in any of its Agent sessions' Transcripts;
    /// a Task without one goes by its Entries and Documents. A folder goes by its newest Task.
    func changed(_ record: Record, in vault: Vault) -> Double {
        if record.kind == .folder {
            return Tree.children(of: record.id, in: vault).map { changed($0, in: vault) }.max() ?? 0
        }
        let parts = vault.records.values.filter { !$0.deleted && $0.body.task == record.id }
        let messages = parts.filter { $0.kind == .session }.compactMap { active[key($0)] }
        if let last = messages.max() { return last }
        let notes = parts.map { Double(max($0.body.at ?? 0, $0.body.edited ?? 0)) }
        return max(Double(record.body.edited ?? 0), notes.max() ?? 0)
    }

    /// Every Task and folder by how recently it changed, for a list to keep while the user
    /// aims at it: a Task moving up as its Agent writes would move under the finger or pointer.
    func order() -> [String: Int] {
        var ranks: [String: Int] = [:]
        func walk(_ parent: String?, in vault: Vault) {
            for record in children(of: parent, in: vault, order: [:]) {
                ranks[record.id] = ranks.count
                if record.kind == .folder { walk(record.id, in: vault) }
            }
        }
        vaults.forEach { walk(nil, in: $0) }
        return ranks
    }

    /// The folders and Tasks directly inside `parent` in a kept `order`, those new to it first;
    /// with no order kept, the most recently changed first.
    func children(of parent: String?, in vault: Vault, order: [String: Int]) -> [Record] {
        Tree.children(of: parent, in: vault)
            .map { ($0, changed($0, in: vault)) }
            .sorted { $0.1 > $1.1 }
            .enumerated()
            .sorted { (order[$0.element.0.id] ?? -1, $0.offset) < (order[$1.element.0.id] ?? -1, $1.offset) }
            .map(\.element.0)
    }

    /// The finished-turn count the user has seen, by `machine:pane`, so a turn finished while
    /// they looked elsewhere, or while the app was closed, still shows.
    private var seen: [String: UInt64] = UserDefaults.standard.dictionary(forKey: "seen") as? [String: UInt64] ?? [:]

    private func key(_ session: Record) -> String { panes.key(of: session) }

    /// Gives each session recorded before Sesh kept names the name of the Agent it owns.
    private func name(from read: Panes) {
        for vault in vaults {
            for var session in vault.all(.session) {
                guard let name = read.name(of: session) else { continue }
                session.body.name = name
                vault.write(session)
            }
        }
    }

    /// Whether the session's pane may still hold its Agent, as far as Sesh knows, so stopping it
    /// stops nothing else.
    func holdsPane(_ session: Record) -> Bool { panes.holds(session) }

    /// An Agent waiting on the user outranks one working, which outranks one finished unseen.
    func mark(of session: Record) -> Mark? { panes.mark(of: session, seen: seen) }

    /// One mark for each of the Task's running Agents, in the order of their Tabs; those without one come last.
    func marks(ofTask task: String) -> [Mark] {
        let order = tabs[task] ?? []
        let place = { (session: Record) in (order.firstIndex(of: .session(session.id)) ?? .max, session.body.title ?? "", session.id) }
        return (vault(of: task)?.children(.session, task: task) ?? []).sorted { place($0) < place($1) }.compactMap(mark(of:))
    }

    /// The open Agent session counts as seen, and so does every pane met for the first time.
    func markSeen() {
        var changed = false
        for (key, state) in panes.live where seen[key] == nil {
            seen[key] = state.done
            changed = true
        }
        if let task = selection, case .session(let id)? = current[task], let session = vault(of: id)?.records[id],
           let state = panes.live[key(session)], seen[key(session)] != state.done {
            seen[key(session)] = state.done
            changed = true
        }
        guard changed else { return }
        UserDefaults.standard.set(seen.mapValues { NSNumber(value: $0) }, forKey: "seen")
        objectWillChange.send()
    }

    /// Interrupts an Unfiled Agent and closes its pane.
    func stop(_ item: Unfiled) async {
        _ = await TaskActions.machine(item.machine).follower.stop(item.pane)
        panes.unfiled[item.machine ?? ""]?.removeAll { $0 == item }
    }

    /// Makes an Unfiled Agent session part of `task`; it never goes back.
    func adopt(_ item: Unfiled, into task: String) {
        guard let vault = vault(of: task) else { return }
        let session = vault.create(.session, .init(
            title: "\(item.agent.title) in \((item.cwd as NSString).lastPathComponent)", task: task,
            position: Double(Date().timeIntervalSince1970), machine: item.machine, path: item.cwd, pane: item.pane,
            name: item.named, agent: item.agent.rawValue))
        panes.unfiled[item.machine ?? ""]?.removeAll { $0 == item }
        open(.session(session.id), in: task)
    }

    func adoptIntoNewTask(_ item: Unfiled, in vault: Vault) {
        adopt(item, into: newTask(item.name, in: vault, parent: nil).id)
    }

    // MARK: Subagents

    /// Claude keeps a subagent's Transcript beside its parent's, under `subagents`, with a
    /// `.meta.json` naming the tool call that started it.
    private func openSubagent(_ call: String, title: String, of session: Record, transcript: String) async {
        guard let task = session.body.task else { return }
        let folder = (transcript as NSString).deletingPathExtension + "/subagents"
        let machine = TaskActions.machine(session.body.machine)
        let ran = await machine.run("grep -l \(quote("\"toolUseId\":\"\(call)\"")) \(quote(folder))/*.meta.json | head -n 1")
        let meta = ran.out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ran.ok, meta.hasSuffix(".meta.json") else {
            conversations[session.id]?.problem = "Claude has not written a Transcript for this subagent yet."
            return
        }
        open(.subagent(session: session.id, path: String(meta.dropLast(".meta.json".count)) + ".jsonl", title: title), in: task)
    }

    func subagentConversation(path: String, of session: Record) -> Conversation {
        if let known = subagents[path] { return known }
        let conversation = Conversation(source: .file(path: path, agent: .claude), agent: .claude,
                                        runner: TaskActions.machine(session.body.machine))
        conversation.openPath = { [weak self, weak conversation] file in
            guard let self, let vault = self.vault(of: session.id), let current = vault.records[session.id] else { return }
            let wrote = (conversation?.rows ?? []).flatMap(\.entries).compactMap(\.file)
            Task { await TaskActions.open(file, from: current, wrote: wrote, named: conversation?.said ?? [], in: vault, library: self) }
        }
        conversation.openSubagent = { [weak self, weak conversation] call, title in
            guard let self, let transcript = conversation?.transcript else { return }
            Task { await self.openSubagent(call, title: title, of: session, transcript: transcript) }
        }
        conversation.links = vault(of: session.id)?.settings.body.links ?? []
        subagents[path] = conversation
        return conversation
    }

    /// Read-only Conversations of Transcript files, a subagent's or a found one's, by path.
    private var subagents: [String: Conversation] = [:]

    // MARK: Terminals

    /// Attached views of sesh-mux panes, by Terminal record or by Agent session; an attach is a
    /// view only, and the pane keeps running in sesh-mux when it goes.
    let terminals = Terminals()
    /// Which Agent sessions show their own terminal rather than their Conversation.
    @Published var terminalFace: Set<String> = []

    // MARK: Ending and resuming

    /// The machines whose Agents the last poll listed, by alias, "" for the Mac.
    @Published private(set) var listed: Set<String> = []
    /// Agent sessions being started again, with when to give up waiting for the follower to list
    /// each, as sesh-mux lists an Agent only once it is up.
    @Published private var resuming: [String: Date] = [:]
    private static let resumeGrace: TimeInterval = 30
    /// Bumped when a session's Conversation must be loaded afresh, from its pane or its copy.
    @Published private(set) var reloads: [String: Int] = [:]

    /// Whether the session's Agent runs, the one answer every view reads.
    func life(of session: Record) -> Panes.Life {
        panes.life(of: session, reachable: reachable(session), starting: launching.contains(session.id),
                   resuming: resuming[session.id] != nil, refused: refused[session.id])
    }

    func ended(_ session: Record) -> Bool { life(of: session) == .ended }

    func isResuming(_ session: Record) -> Bool { life(of: session) == .resuming }

    /// Whether the session shows its Resume bar: its Agent has stopped, or is being started again.
    func resumable(_ session: Record) -> Bool { [.ended, .resuming].contains(life(of: session)) }

    /// Whether the session shows its pane, live or kept from last time, rather than the Vault's
    /// copy of its last Transcript; a session with no copy has only its pane.
    func showsPane(_ session: Record) -> Bool {
        session.body.pane != nil && (life(of: session) != .ended || copy(of: session) == nil || session.body.agent == nil)
    }

    /// The Vault's copy of the session's last Transcript.
    private func copy(of session: Record) -> String? {
        guard let vault = vault(of: session.id), let last = session.body.transcripts?.last else { return nil }
        return "\(vault.folder)/transcripts/\(session.id)/\((last as NSString).lastPathComponent)"
    }

    /// Sessions whose pane held no Agent when it refused a message, with what the follower then
    /// said of it, which a follower started after its Agent stopped can keep saying.
    private var refused: [String: Panes.Live] = [:]

    /// Ends the session in Sesh's eyes if its pane no longer runs its Agent.
    private func stoppedAfterRefusal(_ session: Record) async -> Bool {
        switch await Mux.look(for: session.body.pane ?? "", on: TaskActions.machine(session.body.machine)) {
        case .found(let pane) where pane.agent != nil: return false
        case .unreachable: return false
        case .found, .gone: break
        }
        refused[session.id] = panes.live[key(session)]
        sync()
        return true
    }

    /// Whether the session's machine answers, so Sesh knows whether its Agent runs.
    func reachable(_ session: Record) -> Bool {
        listed.contains(session.body.machine ?? "")
    }

    /// Stops a session's Agent and closes its pane, its Transcripts copied first; the session,
    /// its Conversation and its Tab stay.
    func end(_ session: Record) async {
        await vault(of: session.id)?.copier.copy([session])
        if let pane = session.body.pane, holdsPane(session) { _ = await TaskActions.machine(session.body.machine).follower.stop(pane) }
        panes.live[key(session)] = nil
        sync()
    }

    /// A session the user asked to end while its Agent was busy, until they confirm.
    @Published var ending: Record?
    /// Why the last resume failed, until the user has read it.
    @Published var resumeProblem: String?
    /// What a closed Task's cleanup on its machines could not do, and a way to try it again.
    struct CleanupProblem {
        let message: String
        let retry: () -> Void
    }
    @Published var cleanupProblem: CleanupProblem?

    /// Ends an idle Agent at once; a busy one waits for the user to confirm.
    func askToEnd(_ session: Record) {
        if let mark = mark(of: session), mark >= .background { ending = session } else { Task { await end(session) } }
    }

    func resume(_ session: Record) async {
        guard let vault = vault(of: session.id), let task = session.body.task.flatMap({ vault.records[$0] }) else { return }
        resuming[session.id] = .now + Self.resumeGrace
        if let problem = await TaskActions.resume(vault.records[session.id] ?? session, of: task, in: vault) {
            resuming[session.id] = nil
            resumeProblem = problem
            return
        }
        refused[session.id] = nil
        sync()
    }

    /// Records whether the session's Agent asks permission. A running Agent is started again on
    /// its Transcript, because neither Claude nor Codex can change this while running.
    func setBypass(_ bypass: Bool, for session: Record) async {
        guard let vault = vault(of: session.id), var record = vault.records[session.id] else { return }
        record.body.bypass = bypass
        vault.write(record)
        guard holdsPane(record) else { return }
        await end(record)
        await resume(vault.records[record.id] ?? record)
    }

    /// Every machine an Agent session can start on: the Mac, then each Vault's Host.
    var machines: [Machine] {
        var seen = Set<Machine>()
        return (Machine.here + vaults.compactMap { $0.place.alias == nil ? nil : $0.machine }).filter { seen.insert($0).inserted }
    }

    /// Starts an ended session's Agent again elsewhere or as a fork, from the Vault's copy of
    /// its last Transcript, in `folder` if one is given. Moved, it stays the same session; a fork is a new one beside it.
    func resume(_ session: Record, as resumption: Resumption, in folder: String? = nil) async {
        guard resumption != .here || folder != nil else { return await resume(session) }
        guard let vault = vault(of: session.id), let agent = session.body.agent.flatMap(Agent.init),
              let copy = copy(of: session), let task = session.body.task else { return }
        await vault.copier.copy([session])
        let target = if case .on(let machine) = resumption { machine } else { TaskActions.machine(session.body.machine) }
        guard let placed = await place(copy, agent: agent, from: vault.machine, on: target, fork: resumption == .fork, folder: folder, in: vault) else { return }
        var record = vault.records[session.id] ?? session
        if resumption == .fork {
            record = vault.create(.session, .init(title: "\(record.body.title ?? agent.title) (fork)", task: task,
                                                  position: Double(Date().timeIntervalSince1970), agent: agent.rawValue))
        }
        record.body.machine = target.alias
        record.body.path = placed.cwd
        record.body.pane = nil
        record.body.transcripts = (resumption == .fork ? [] : record.body.transcripts ?? []) + [placed.path]
        vault.write(record)
        open(.session(record.id), in: task)
        await resume(record)
    }

    /// Makes a found Transcript an Agent session of `task` and starts its Agent as `resumption`
    /// says; the session's Tab takes the found one's place.
    func resume(found tab: TabItem, in task: String, as resumption: Resumption) async {
        guard case .found(let alias, let path, let name, let title) = tab, let agent = Agent(rawValue: name),
              let vault = vault(of: task) else { return }
        let source = TaskActions.machine(alias)
        let target = if case .on(let machine) = resumption { machine } else { source }
        guard let placed = await place(path, agent: agent, from: source, on: target, fork: resumption == .fork, in: vault) else { return }
        let session = vault.create(.session, .init(
            title: title, task: task, position: Double(Date().timeIntervalSince1970), machine: target.alias,
            path: placed.cwd, agent: agent.rawValue, transcripts: [placed.path]))
        close(tab, in: task)
        open(.session(session.id), in: task)
        await resume(session)
    }

    private func place(_ path: String, agent: Agent, from source: Machine, on target: Machine, fork: Bool, folder: String? = nil,
                       in vault: Vault) async -> Placed? {
        let config = source == target ? TaskActions.claudeConfig(of: path) : TaskActions.claudeConfig(vault, on: target)
        switch await TaskActions.place(path, agent: agent, from: source, on: target, fork: fork, config: config, folder: folder) {
        case .success(let placed): return placed
        case .failure(let failure):
            resumeProblem = failure.message
            return nil
        }
    }

    /// A found Transcript, read from its machine while its Tab is open.
    func foundConversation(_ path: String, agent: Agent, on machine: String?) -> Conversation {
        if let known = subagents[path] { return known }
        let conversation = Conversation(source: .file(path: path, agent: agent), agent: agent, runner: TaskActions.machine(machine))
        subagents[path] = conversation
        return conversation
    }

    func reload(_ id: String) {
        conversations.removeValue(forKey: id)?.unfollow()
        terminalFace.remove(id)
        reloads[id, default: 0] += 1
    }

    /// A shell in a new sesh-mux pane of the Task's Workspace, recorded so it reopens after a
    /// restart: in the Worktree when the machine has it, else at home.
    func openTerminal(in task: Record, on machine: Machine) async -> String? {
        guard let vault = vault(of: task.id) else { return nil }
        if let problem = await machine.prepare() { return problem }
        switch await TaskActions.pane(for: task, on: machine, label: "Terminal") {
        case .failure(let failure): return failure.message
        case .success(let (opened, folder)):
            let terminal = vault.create(.tab, .init(
                title: "Terminal", task: task.id, position: Date().timeIntervalSince1970,
                machine: machine.alias, path: folder, pane: opened.pane, kind: "terminal"))
            open(.terminal(terminal.id), in: task.id)
            return nil
        }
    }

    /// Opens a Terminal on `machine` in the place of the Terminal `id`, whose shell ends.
    func moveTerminal(_ id: String, to machine: Machine, in task: Record) async -> String? {
        if let problem = await openTerminal(in: task, on: machine) { return problem }
        if let made = current[task.id], made != .terminal(id) { turn(.terminal(id), into: made, in: task.id) }
        closeTerminal(id)
        return nil
    }

    /// Closing a Terminal Tab ends its shell; the record goes with it.
    private func closeTerminal(_ id: String) {
        terminals.forget(id)
        guard let vault = vault(of: id), let record = vault.records[id] else { return }
        if let pane = record.body.pane {
            let machine = TaskActions.machine(record.body.machine)
            Task { await Mux.close(pane, on: machine) }
        }
        vault.delete(record)
    }

    // MARK: Bookmarks and links

    private var drafts = UserDefaults.standard.dictionary(forKey: "drafts") as? [String: String] ?? [:]

    /// Unsent text by what it is for, kept across Tab switches and restarts.
    func draft(for key: String) -> String { drafts[key] ?? "" }

    func saveDraft(_ text: String, for key: String) {
        guard drafts[key] != (text.isEmpty ? nil : text) else { return }
        drafts[key] = text.isEmpty ? nil : text
        UserDefaults.standard.set(drafts, forKey: "drafts")
    }

    /// Items a link asked for in Conversations not open yet.
    private var pendingFocus: [String: String] = [:]

    static func link(vault: String, session: String, item: String) -> URL? {
        URL(string: "sesh://\(vault)/\(session)/\(item)")
    }

    func copyLink(_ entry: SessionLog.Entry, in session: String) {
        guard let vault = vault(of: session), let url = Self.link(vault: vault.name, session: session, item: entry.id) else { return }
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        #else
        UIPasteboard.general.url = url
        #endif
    }

    /// An Entry in the session's Task quoting the item, with a link back to it.
    func bookmark(_ entry: SessionLog.Entry, in session: String) {
        guard let vault = vault(of: session), let record = vault.records[session], let task = record.body.task,
              let url = Self.link(vault: vault.name, session: session, item: entry.id) else { return }
        let source = (entry.text?.isEmpty == false ? entry.text : nil) ?? entry.summary
        let lines = source.split(separator: "\n", omittingEmptySubsequences: true).prefix(3)
        let quote = lines.map { "> " + $0 }.joined(separator: "\n")
        let name = record.body.title ?? "Agent session"
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        _ = vault.create(.entry, .init(text: "\(quote)\n\n[\(name)](\(url.absoluteString))", task: task, edited: now, at: now))
    }

    /// Takes back an item's Bookmarks: deletes each Entry linking to it that was never edited, and
    /// shows the Journal when one was, since the user wrote in it.
    func unbookmark(_ entry: SessionLog.Entry, in session: String) {
        guard let vault = vault(of: session), let task = vault.records[session]?.body.task else { return }
        let link = "\(session)/\(entry.id)"
        let linking = vault.all(.entry).filter { Self.linked(in: $0.body.text ?? "", vault: vault.name).contains(link) }
        let untouched = linking.filter { $0.body.edited == $0.body.at }
        untouched.forEach(vault.delete)
        if untouched.count < linking.count { open(.journal, in: task) }
    }

    /// The items each Agent session of the Vault has a Journal Entry linking to, by session.
    private func bookmarks(in vault: Vault) -> [String: Set<String>] {
        var marks: [String: Set<String>] = [:]
        for entry in vault.all(.entry) {
            for link in Self.linked(in: entry.body.text ?? "", vault: vault.name) {
                let parts = link.split(separator: "/")
                if parts.count == 2 { marks[String(parts[0]), default: []].insert(String(parts[1])) }
            }
        }
        return marks
    }

    /// The `session/item` of every link into the Vault that a text holds.
    private static func linked(in text: String, vault: String) -> [String] {
        let prefix = "sesh://\(vault)/"
        guard text.contains(prefix) else { return [] }
        return text.components(separatedBy: prefix).dropFirst().map { String($0.prefix { !")>] \n\t".contains($0) }) }
    }

    /// Opens what a `sesh://` link names: an item of an Agent session, in whichever Task has it.
    func follow(_ url: URL) -> Bool {
        guard url.scheme == "sesh", let name = url.host(), let vault = vaults.first(where: { $0.name == name }) else { return false }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard let session = parts.first, let record = vault.records[session], let task = record.body.task else { return false }
        open(.session(session), in: task)
        if let item = parts.dropFirst().first {
            if let conversation = conversations[session] { Task { await conversation.reveal(item) } } else { pendingFocus[session] = item }
        }
        return true
    }

    /// Moves an Agent session or Document to another Task of the same Vault, Tab and all.
    @discardableResult
    func move(_ id: String, to task: String) -> Bool {
        guard let vault = vault(of: id), var record = vault.records[id], record.kind == .session || record.kind == .document,
              let from = record.body.task, from != task, vault.records[task] != nil else { return false }
        record.body.task = task
        vault.write(record)
        let tab: TabItem = record.kind == .session ? .session(id) : .document(id)
        remove(tab, from: from)
        open(tab, in: task)
        return true
    }

    func open(_ tab: TabItem, in task: String) {
        if tab != .journal, !(tabs[task] ?? []).contains(tab) { tabs[task, default: []].append(tab) }
        current[task] = tab
        selection = task
    }

    /// A Tab whose closing would lose something, held until the user confirms.
    struct Closing: Identifiable {
        let tab: TabItem
        let task: String
        let loss: String
        var id: TabItem { tab }
    }

    @Published var closing: Closing?

    /// Closes a Tab; one holding unsaved edits or a shell running a program asks first, unless `confirmed`.
    func close(_ tab: TabItem, in task: String, confirmed: Bool = false) {
        if !confirmed, case .terminal(let id) = tab, let record = vault(of: id)?.records[id], let pane = record.body.pane {
            Task {
                if await Mux.bare(pane, on: TaskActions.machine(record.body.machine)) { close(tab, in: task, confirmed: true) }
                else if let loss = loss(closing: tab) { closing = Closing(tab: tab, task: task, loss: loss) }
            }
            return
        }
        if !confirmed, let loss = loss(closing: tab) { return closing = Closing(tab: tab, task: task, loss: loss) }
        switch tab {
        case .terminal(let id): closeTerminal(id)
        case .document(let id): documents[id] = nil
        case .preview(let files): previews[files] = nil
        case .new(let id):
            newTabs.removeValue(forKey: id)?.close()
            forgetNew(id)
        default: break
        }
        remove(tab, from: task)
    }

    /// The new Tabs open on this device, by id.
    @Published private(set) var newTabs: [String: NewAgentTab] = [:]

    /// Opens a new Tab at once, its Agent warming up behind it while the user writes.
    func openNew(in task: String) {
        guard let vault = vault(of: task), let record = vault.records[task] else { return }
        let tab = NewAgentTab(task: record, in: vault, library: self)
        newTabs[tab.id] = tab
        open(.new(tab.id), in: task)
        tab.warm()
    }

    /// Puts `tab` where `old` was on the strip, as what it became.
    func turn(_ old: TabItem, into tab: TabItem, in task: String) {
        if case .new(let id) = old {
            newTabs[id] = nil
            forgetNew(id)
        }
        tabs[task]?.removeAll { $0 == tab }
        if let index = tabs[task]?.firstIndex(of: old) { tabs[task]?[index] = tab } else { tabs[task, default: []].append(tab) }
        current[task] = tab
        selection = task
    }

    /// Takes back the unsent Agent sessions this device warmed and no new Tab holds any more,
    /// as when the app quit with one open.
    private func sweep(_ vault: Vault) {
        let held = Set(newTabs.values.compactMap(\.warming))
        for session in vault.all(.session) where session.body.unsent?.device == Device.id && !held.contains(session.id) {
            guard sweeping[session.id] == nil else { continue }
            sweeping[session.id] = Task {
                await TaskActions.discard(session, in: vault)
                sweeping[session.id] = nil
            }
        }
    }

    private var sweeping: [String: Task<Void, Never>] = [:]

    /// The choices of the new Tabs open here, by id, so each reopens after a restart.
    private var keptNew = UserDefaults.standard.data(forKey: "newTabs").flatMap {
        try? JSONDecoder().decode([String: NewAgentTab.Kept].self, from: $0)
    } ?? [:] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(keptNew), forKey: "newTabs") }
    }

    func keep(_ tab: NewAgentTab) { keptNew[tab.id] = tab.kept }

    private func forgetNew(_ id: String) {
        keptNew[id] = nil
        saveDraft("", for: "new.\(id)")
    }

    /// Opens again the new Tabs the app quit with, once their Task has loaded. Each warms a fresh
    /// Agent after the sweep has taken back the one the last run left.
    private func reopenNew(in vault: Vault) {
        for (task, open) in tabs {
            guard let record = vault.records[task], !record.deleted else { continue }
            for case .new(let id) in open where newTabs[id] == nil {
                let tab = NewAgentTab(task: record, in: vault, library: self, id: id, kept: keptNew[id])
                newTabs[id] = tab
                tab.warm(after: Array(sweeping.values))
            }
        }
    }

    private func loss(closing tab: TabItem) -> String? {
        switch tab {
        case .terminal: "The program running in this Terminal stops with its shell."
        case .document(let id) where documents[id]?.dirty == true:
            "Your edits to \(vault(of: id)?.records[id]?.body.title ?? "this Document") are not saved."
        case .preview(let files) where previews[files]?.dirty == true:
            "Your edits to \(previews[files]?.path.map { ($0 as NSString).lastPathComponent } ?? "this file") are not saved."
        default: nil
        }
    }

    /// Takes a Tab off the strip, the one after it chosen in its place, as a browser does.
    private func remove(_ tab: TabItem, from task: String) {
        guard let index = tabs[task]?.firstIndex(of: tab) else { return }
        tabs[task]?.remove(at: index)
        guard current[task] == tab else { return }
        let left = tabs[task] ?? []
        current[task] = left.isEmpty ? .journal : left[min(index, left.count - 1)]
    }

    /// Documents being read or edited, kept while the app runs so a switch of Tab keeps the edits.
    private var documents: [String: DocumentText] = [:]

    func document(_ id: String, in vault: Vault) -> DocumentText {
        if let known = documents[id] { return known }
        let document = DocumentText(vault: vault, id: id)
        document.kept = draft(for: "document.\(id)")
        document.keep = { [weak self] text in self?.saveDraft(text, for: "document.\(id)") }
        documents[id] = document
        return document
    }

    /// The file each Files Tab shows in its Preview, by the Files Tab's record.
    @Published private(set) var previews: [String: DocumentText] = [:]

    /// Shows a file in the Preview of the Files Tab `files`, right of it. A Preview holding unsaved
    /// edits is kept first, so they are not lost.
    func preview(_ document: DocumentText, from files: String, in task: String) {
        if previews[files]?.dirty == true { keepPreview(of: files, in: task) }
        previews[files] = document
        let tab = TabItem.preview(files)
        if !(tabs[task] ?? []).contains(tab) {
            let after = tabs[task]?.firstIndex(of: .document(files)).map { $0 + 1 } ?? tabs[task]?.count ?? 0
            tabs[task, default: []].insert(tab, at: after)
        }
        current[task] = tab
        selection = task
    }

    /// Turns a Files Tab's Preview into an ordinary Document of the Task, in the same place on the strip.
    @discardableResult
    func keepPreview(of files: String, in task: String) -> Record? {
        guard let preview = previews[files], let record = preview.adopt(task: task) else { return nil }
        previews[files] = nil
        preview.keep = { [weak self] text in self?.saveDraft(text, for: "document.\(record.id)") }
        documents[record.id] = preview
        let tab = TabItem.document(record.id)
        if let index = tabs[task]?.firstIndex(of: .preview(files)) {
            tabs[task]?.remove(at: index)
            if !(tabs[task] ?? []).contains(tab) { tabs[task]?.insert(tab, at: index) }
        } else {
            open(tab, in: task)
        }
        if current[task] == .preview(files) { current[task] = tab }
        return record
    }
}
