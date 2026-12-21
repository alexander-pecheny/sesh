import Foundation

/// A new Tab of a Task before its first message: what it will be and where, and the unsent Agent
/// session warming up behind those choices, started again whenever one changes. The first message
/// turns it into that Agent session's own Tab; closing it, or choosing another kind of Tab, takes
/// the unsent session back with all it made.
@MainActor
final class NewAgentTab: ObservableObject, Identifiable {
    enum State: Equatable {
        case starting, ready
        /// Nothing starts before the first message, as with a new branch of its own.
        case waiting
        case failed(String)
    }

    let id: String
    let task: String
    let vault: Vault
    private weak var library: Library?

    @Published var agent: Agent { didSet { if agent != oldValue { warm() } } }
    @Published var machine: String? {
        didSet { if machine != oldValue { follow() } }
    }
    /// The repository the Agent works in, nil for none.
    @Published var repo: String? { didSet { if repo != oldValue { warm() } } }
    /// Whether the session gets a new Worktree and branch of its own, made only when it is sent.
    @Published var parallel = false { didSet { if parallel != oldValue { warm() } } }
    @Published var bypass: Bool? { didSet { if bypass != oldValue { warm() } } }
    @Published var remote: Bool? { didSet { if remote != oldValue { warm() } } }
    @Published var code: Bool? { didSet { if code != oldValue { warm() } } }
    @Published private(set) var state = State.starting
    /// The message being written, observed apart from the Tab so that typing redraws the box alone.
    let outbox = Outbox()
    /// The message sent before the Agent was ready, which goes as soon as it is.
    @Published private(set) var sending: String?

    private var session: Record?
    /// The unsent Agent session warming up, which no sweep may take back.
    var warming: String? { session?.id }
    private var chain: Task<Void, Never>?
    private var generation = 0

    /// The choices of a new Tab, kept so that it reopens as it was after a restart; its text is a draft.
    struct Kept: Codable {
        var agent: String
        var machine: String?
        var repo: String?
        var parallel: Bool
        var bypass: Bool?
        var remote: Bool?
        var code: Bool?
    }

    var kept: Kept { Kept(agent: agent.rawValue, machine: machine, repo: repo, parallel: parallel, bypass: bypass, remote: remote, code: code) }
    var draftKey: String { "new.\(id)" }

    init(task: Record, in vault: Vault, library: Library, id: String = UUID().uuidString, kept: Kept? = nil) {
        self.id = id
        self.task = task.id
        self.vault = vault
        self.library = library
        agent = kept.flatMap { Agent(rawValue: $0.agent) } ?? NewTab.last(of: task, among: TaskActions.actions(in: library), in: vault).agent
        machine = kept.map(\.machine) ?? TaskActions.lastMachine(for: task, in: vault, library: library)?.alias
        repo = nil
        if let kept {
            (repo, parallel, bypass, remote, code) = (kept.repo, kept.parallel, kept.bypass, kept.remote, kept.code)
        } else {
            repo = scratchpad ? nil : recents.first
        }
        let key = draftKey
        outbox.text = library.draft(for: key)
        outbox.save = { [weak library] in library?.saveDraft($0, for: key) }
    }

    var record: Record? { vault.records[task] }
    var scratchpad: Bool { record?.scratchpad == true }
    var machines: [Machine] { record.map { TaskActions.machines(for: $0, in: vault) } ?? [] }
    var recents: [String] {
        guard let record, let library else { return [] }
        return TaskActions.recentRepos(for: record, on: machine, home: nil, in: vault, library: library)
    }
    var place: String {
        let place = TaskActions.machine(machine).title
        return repo.map { "\(($0 as NSString).lastPathComponent) on \(place)" } ?? place
    }

    /// Takes, on the machine just chosen, the clone of what the Task or its folder worked on
    /// elsewhere, else the repository used there last.
    private func follow() {
        let chosen = machine
        // A start queued before the change would pair the new machine with the old folder.
        generation += 1
        guard !scratchpad, let record, let library else { return take(nil) }
        Task {
            let matched = await TaskActions.counterpart(for: record, on: TaskActions.machine(chosen), among: recents, in: vault, library: library)
            if machine == chosen { take(matched ?? recents.first) }
        }
    }

    private func take(_ first: String?) {
        if first != repo { repo = first } else { warm() }
    }

    /// Stops any warm Agent and starts one for the choices as they are now. Each start waits for
    /// the one before it, and its cleanup, and for `after`, so two never fight over the Task's Worktree.
    func warm(after: [Task<Void, Never>] = []) {
        library?.keep(self)
        guard sending == nil else { return }
        generation += 1
        let mine = generation
        state = parallel && repo != nil ? .waiting : .starting
        let before = chain
        chain = Task {
            await before?.value
            for other in after { await other.value }
            await discard()
            guard mine == generation, state == .starting else { return }
            await start(branch: nil)
        }
    }

    /// Sends the message now if the Agent is ready, else as soon as it is.
    func send() {
        let message = outbox.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty, sending == nil else { return }
        sending = message
        switch state {
        case .ready: materialize()
        case .waiting:
            state = .starting
            let before = chain
            chain = Task {
                await before?.value
                guard let repo, let task = record else { return }
                let runner = TaskActions.machine(machine)
                let taken = await Git.branches(of: repo, on: runner)
                await start(branch: Start.nextBranch(after: TaskActions.branch(of: task, on: runner), taken: taken))
            }
        case .failed:
            sending = nil
            warm()
            sending = message
        case .starting: break
        }
    }

    /// Takes the message back into the box, before the Agent took it.
    func unsend() {
        sending = nil
    }

    /// Takes the unsent Agent session back, as the Tab closes.
    func close() {
        generation += 1
        sending = nil
        let before = chain
        chain = Task {
            await before?.value
            await discard()
        }
    }

    private func start(branch: String?) async {
        guard let task = record else { return }
        let (runner, repo) = (TaskActions.machine(machine), repo)
        let mine = generation
        // What the repository had before, so taking the session back removes only what its start made.
        let before = repo == nil ? nil : (worktrees: await Git.worktrees(of: repo ?? "", on: runner),
                                          branches: await Git.branches(of: repo ?? "", on: runner),
                                          workspaces: await Mux.workspaces(on: runner))
        var made: Record?
        let result = await TaskActions.startSession(agent, for: task, on: runner, repo: repo, branch: branch, remote: remote,
                                                    bypass: bypass, code: code, in: vault) { [vault, self] session in
            var record = session
            let path = session.body.path ?? ""
            let worktree = before.map { !$0.worktrees.contains(path) && path != repo } ?? false
            let branch = session.body.branch ?? vault.records[task.id]?.body.branch
            record.body.unsent = .init(device: Device.id, worktree: worktree,
                                       branch: worktree && !(branch.map { before?.branches.contains($0) ?? true } ?? true))
            vault.write(record)
            made = record
            self.session = record
        }
        if let before, var record = made, record.body.unsent?.worktree == true {
            // sesh-mux opens the repository itself as a Workspace to make a Worktree, if none was open.
            let name = ((repo ?? "") as NSString).lastPathComponent
            let own = vault.records[task.id]?.body.workspace
            record.body.unsent?.opened = await Mux.workspaces(on: runner)
                .filter { before.workspaces[$0.key] == nil && $0.key != own && $0.value == name }.map(\.key)
            if vault.records[record.id]?.body.unsent != nil { vault.write(record) }
            made = record
            if session?.id == record.id { session = record }
        }
        switch result {
        case .success:
            guard mine == generation else { return }
            state = .ready
            if sending != nil { materialize() }
        case .failure(let failure):
            // The session went with its Agent, but not what was made for it.
            if let made { await TaskActions.discard(made, in: vault) }
            session = nil
            guard mine == generation else { return }
            state = .failed(failure.message)
            outbox.text = sending ?? outbox.text
            sending = nil
        }
    }

    private func discard() async {
        guard let session else { return }
        self.session = nil
        await TaskActions.discard(vault.records[session.id] ?? session, in: vault)
    }

    /// The session is sent its first message and becomes an ordinary Agent session in this Tab's place.
    private func materialize() {
        guard let message = sending, var record = session.flatMap({ vault.records[$0.id] }), let library else { return }
        record.body.unsent = nil
        vault.write(record)
        session = nil
        outbox.text = ""
        library.turn(.new(id), into: .session(record.id), in: task)
        Task {
            let conversation = await library.conversation(for: record)
            if let failed = await conversation.send(message) {
                conversation.takeBack(message)
                conversation.problem = failed
            }
        }
    }
}

extension TaskActions {
    /// Takes back an unsent Agent session: stops its Agent and removes the Worktree and branch it
    /// alone made, leaving the Task as it was. A Worktree another session or Terminal took up
    /// meanwhile stays, and passes to an unsent session among them to remove later.
    static func discard(_ session: Record, in vault: Vault) async {
        guard let unsent = session.body.unsent else { return }
        let runner = machine(session.body.machine)
        if vault.records[session.id] != nil { vault.delete(vault.records[session.id] ?? session) }
        if let pane = session.body.pane { _ = await runner.follower.stop(pane) }
        guard let path = session.body.path else { return }
        if path.contains("/.sesh/scratch/") { _ = await runner.run("rmdir \(quote(path))") }
        guard unsent.worktree == true, var task = session.body.task.flatMap({ vault.records[$0] }) else { return }
        let others = vault.records.values.filter {
            !$0.deleted && $0.id != session.id && $0.body.path == path && ($0.kind == .session || $0.kind == .tab)
        }
        let own = task.body.path == path
        guard others.isEmpty else {
            if var heir = others.first(where: { $0.body.unsent != nil }) {
                heir.body.unsent = unsent
                vault.write(heir)
            }
            return
        }
        let repo = session.body.repo ?? task.body.repo ?? path
        if path != repo, await Git.linked(path, on: runner) {
            let force = await Git.clean(path, on: runner)
            let open = await Mux.workspaces(on: runner)
            let ran = if own, let workspace = task.body.workspace, open[workspace] != nil {
                await Mux.removeWorktree(of: workspace, force: force, on: runner)
            } else {
                await Git.removeWorktree(path, of: repo, force: force, on: runner)
            }
            guard ran.ok else { return }
            _ = await runner.run("rmdir \"$(dirname \(quote(path)))\" 2>/dev/null")
            for workspace in unsent.opened ?? [] { await Mux.closeWorkspace(workspace, on: runner) }
            if unsent.branch == true, let branch = session.body.branch ?? task.body.branch {
                _ = await runner.run("git -C \(shellPath(repo)) branch -d \(quote(branch))")
            }
        } else if own, let workspace = task.body.workspace {
            await Mux.closeWorkspace(workspace, on: runner)
        }
        guard own else { return }
        task = vault.records[task.id] ?? task
        (task.body.machine, task.body.repo, task.body.path, task.body.workspace) = (nil, nil, nil, nil)
        vault.write(task)
    }
}
