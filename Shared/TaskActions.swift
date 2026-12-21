import Foundation

/// What a Task does on its machines: make its Worktree, find its sesh-mux Workspace, start
/// Agent sessions in it (ADR 0009).
@MainActor
enum TaskActions {
    static func machine(_ alias: String?) -> Machine { .named(alias) }

    /// The machines a Task can start Tabs on: its Worktree's first, then the Vault's and the Mac.
    static func machines(for task: Record, in vault: Vault) -> [Machine] {
        let own = task.body.path == nil ? [] : [machine(task.body.machine)]
        let all = own + (vault.place.alias == nil ? Machine.here : [vault.machine] + Machine.here)
        var seen = Set<Machine>()
        return all.filter { seen.insert($0).inserted }
    }

    /// The folder Claude keeps its account in for a Vault's sessions on `machine`, as set on
    /// this device; nil for Claude's own default.
    static func claudeConfig(_ vault: Vault, on machine: Machine) -> String? {
        (UserDefaults.standard.dictionary(forKey: "claudeConfig") as? [String: String])?["\(vault.place.name)|\(machine.id)"]
    }

    static func setClaudeConfig(_ config: String, _ vault: Vault, on machine: Machine) {
        var all = UserDefaults.standard.dictionary(forKey: "claudeConfig") as? [String: String] ?? [:]
        all["\(vault.place.name)|\(machine.id)"] = config.isEmpty ? nil : config
        UserDefaults.standard.set(all, forKey: "claudeConfig")
    }

    /// Whether a Claude session starts with remote control: its own choice, else its Vault's.
    /// Code Mode turns remote control off.
    static func remote(of session: Record, in vault: Vault) -> Bool {
        !code(of: session, in: vault) && (session.body.remote ?? vault.settings.body.remote ?? true)
    }

    /// Whether a Claude session starts in Code Mode: its own choice, else its Vault's.
    static func code(of session: Record, in vault: Vault) -> Bool {
        session.body.agent == Agent.claude.rawValue && (session.body.code ?? vault.settings.body.code ?? false)
    }

    /// Whether an Agent session runs without asking permission: its own choice, else its Vault's.
    static func bypass(of session: Record, in vault: Vault) -> Bool {
        session.body.bypass ?? vault.settings.body.bypass ?? true
    }

    /// The branch a title suggests, under the user's name as sesh-mux's own branches are.
    static func branch(for title: String, user: String) -> String {
        let slug = Names.slug(title)
        return "\(user)/\(slug.isEmpty ? "task" : slug)"
    }

    /// The Task's Workspace on `machine`, made if sesh-mux has none, and a fresh pane in it.
    static func pane(for task: Record, on machine: Machine, label: String, folder wanted: String? = nil) async -> Result<(Mux.Opened, String), Mux.Failure> {
        let title = task.body.title ?? "Task"
        let open = await Mux.workspaces(on: machine)
        // sesh-mux gives a closed Workspace's id to the next, so one labelled otherwise is another Task's.
        let known = task.body.workspace.flatMap { open[$0] == title && machine.alias == task.body.machine ? $0 : nil }
        let workspace = known ?? open.first { $0.value == title }?.key
        let folder: String
        if let wanted {
            folder = wanted
        } else if let path = task.body.path, machine.alias == task.body.machine {
            folder = path
        } else {
            folder = (await machine.run("printf %s \"$HOME\"")).out
        }
        guard let workspace else { return await Mux.workspace(folder, label: title, on: machine).map { ($0, folder) } }
        return await Mux.tab(in: workspace, folder: folder, label: label, on: machine).map { ($0, folder) }
    }

    /// Starts `agent` for the Task, in a Worktree of `repo` when one is given: the Task's, or a
    /// new one on `branch` for this session alone. It adopts the new Agent session from birth.
    /// The session is made, and `made` told, once its pane is; an Agent that then fails to start
    /// takes its session with it.
    static func startSession(_ agent: Agent, for task: Record, on machine: Machine, repo given: String?, branch: String? = nil,
                             remote: Bool? = nil, bypass: Bool? = nil, code: Bool? = nil, in vault: Vault, made: (Record) -> Void) async -> Result<Record, Mux.Failure> {
        if let problem = await machine.prepare() { return .failure(Mux.Failure(problem)) }
        var place = Start.Place(), repo = given
        if task.scratchpad {
            let made = await machine.run("mkdir -p ~/.sesh/scratch && mktemp -d ~/.sesh/scratch/XXXXXX")
            guard made.ok else { return .failure(Mux.Failure(made.problem)) }
            place.folder = made.out.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let home = given == nil ? "" : (await machine.run("printf %s \"$HOME\"")).out
        if let given, given.hasPrefix("~/") { repo = home + given.dropFirst(1) }
        if let repo {
            let made = if let branch {
                await Start.worktree(branch, of: repo, after: self.branch(of: vault.records[task.id] ?? task, on: machine), on: machine)
            } else {
                await worktree(for: task, repo: repo, home: home, on: machine, in: vault)
            }
            switch made {
            case .failure(let failure): return .failure(failure)
            case .success(let made): place = made
            }
        }
        let current = vault.records[task.id] ?? task
        if place.pane == nil {
            if let folder = place.folder { await Git.watch(folder, on: machine) }
            switch await pane(for: current, on: machine, label: agent.title, folder: place.folder) {
            case .failure(let failure): return .failure(failure)
            case .success(let value): (place.pane, place.folder) = (value.0.pane, value.1)
            }
        }
        let name = Names.free(Names.slug("\(current.body.title ?? "task")-\(agent.rawValue)"), taken: await Mux.agentNames(on: machine))
        let session = Start.session(agent, for: task.id, on: machine.alias, at: place, repo: repo, remote: remote, bypass: bypass,
                                    code: code, name: name, in: vault)
        made(session)
        if let problem = await machine.follower.start(agent, name: name, pane: place.pane ?? "", config: claudeConfig(vault, on: machine),
                                                      remote: Self.remote(of: session, in: vault), bypass: Self.bypass(of: session, in: vault),
                                                      code: Self.code(of: session, in: vault)) {
            vault.delete(vault.records[session.id] ?? session)
            return .failure(Mux.Failure(problem))
        }
        return .success(vault.records[session.id] ?? session)
    }

    /// The Task's own branch, or the one its title suggests while a model is still naming it.
    static func branch(of task: Record, on machine: Machine) -> String {
        if let named = task.body.branch, !named.hasSuffix("/") { return named }
        return branch(for: task.body.title ?? "Task", user: user(on: machine))
    }

    /// The Task's Worktree of `repo` on `machine`, made on first use with the Task's branch, and
    /// the fresh Workspace's own pane when it was made just now.
    static func worktree(for task: Record, repo: String, home: String, on machine: Machine, in vault: Vault) async -> Result<Start.Place, Mux.Failure> {
        let current = vault.records[task.id] ?? task
        if let path = current.body.path, current.body.repo == repo, current.body.machine == machine.alias {
            return .success(Start.Place(folder: path, branch: current.body.branch))
        }
        if let path = current.body.path, path != repo, await Git.isWorktree(path, of: repo, on: machine) {
            return .success(Start.Place(folder: path, branch: current.body.branch))
        }
        let known = vault.children(.session, task: task.id).first {
            $0.body.repo.map { Start.abbreviate($0, home: home) } == Start.abbreviate(repo, home: home) && $0.body.machine == machine.alias && $0.body.path != nil && $0.body.path != repo
                && ($0.body.branch ?? current.body.branch) == current.body.branch
        }
        if let path = known?.body.path { return .success(Start.Place(folder: path, branch: current.body.branch)) }
        let title = current.body.title ?? "Task"
        let user = user(on: machine)
        let branch: String
        if let named = current.body.branch, !named.hasSuffix("/") {
            branch = named
        } else {
            branch = await suggestBranch(for: title, user: user, in: vault) ?? self.branch(for: title, user: user)
        }
        // A missing or empty folder becomes a new repo. One with no commits yet has no HEAD to
        // branch a worktree from, so it is used as is.
        let folder = quote(repo)
        let born = await machine.run(
            "[ -n \"$(command ls -A \(folder) 2>/dev/null)\" ] || { mkdir -p \(folder) && command git -C \(folder) init -q; }; "
                + "command git -C \(folder) rev-parse --verify -q HEAD").ok
        if born { await Git.update(repo, on: machine) } else { await Git.watch(repo, on: machine) }
        let made = born
            ? await Mux.worktree(repo, branch: branch, label: title, on: machine)
            : await Mux.workspace(repo, label: title, on: machine)
        let place = { (opened: Mux.Opened) in
            Start.Place(folder: opened.path ?? repo, pane: opened.pane, branch: born ? opened.branch ?? branch : nil)
        }
        guard current.body.path == nil else { return made.map(place) }
        switch made {
        case .failure(let failure): return .failure(failure)
        case .success(let opened):
            var record = vault.records[task.id] ?? current
            record.body.machine = machine.alias
            record.body.repo = repo
            record.body.path = opened.path ?? repo
            if born { record.body.branch = opened.branch ?? branch }
            record.body.workspace = opened.workspace
            vault.write(record)
            return .success(place(opened))
        }
    }

    /// The machine a new Tab of the Task opens on: the one used last by the Task, then by its
    /// folder, then by its Vault, then anywhere.
    static func lastMachine(for task: Record, in vault: Vault, library: Library) -> Machine? {
        let options = machines(for: task, in: vault)
        let used = Tree.nearest(actions(in: library), to: task, in: vault).lazy.map { machine($0.body.machine) }
        return used.first(where: options.contains) ?? options.first
    }

    /// Every Agent session and Terminal ever opened, closed Terminals included.
    static func actions(in library: Library) -> [Record] {
        library.vaults.flatMap { vault in
            vault.all(.session) + vault.records.values.filter { $0.kind == .tab && $0.body.kind == "terminal" }
        }
    }

    /// The repositories a new session of the Task may want on `machine`: the Task's own last
    /// used first, then its folder's, then the newest used anywhere.
    static func recentRepos(for task: Record, on machine: String?, home: String?, in vault: Vault, library: Library) -> [String] {
        let sessions = Tree.nearest(library.vaults.flatMap { $0.all(.session) }, to: task, in: vault).filter { $0.body.machine == machine }
        let mine = sessions.filter { $0.body.task == task.id }.compactMap(\.body.repo)
        let tasks = library.vaults.flatMap { $0.all(.task) }.filter { $0.body.machine == machine }
        let own = task.body.machine == machine ? [task.body.repo].compactMap { $0 } : []
        return Start.recent(mine + own + sessions.compactMap(\.body.repo) + tasks.compactMap(\.body.repo), home: home)
    }

    /// The repository on `machine` that the Task works in: its own when its Worktree is there, else
    /// a clone of the repository the Task, or else its folder, used elsewhere, found among
    /// `candidates`, at the same place under the home folder, or next to the candidates. Sessions
    /// already on `machine` do not count, as some opened in the wrong repository.
    static func counterpart(for task: Record, on machine: Machine, among candidates: [String], in vault: Vault, library: Library) async -> String? {
        if task.body.machine == machine.alias, let repo = task.body.repo { return repo }
        let near = Tree.nearest(library.vaults.flatMap { $0.all(.session) }, to: task, in: vault)
            .filter { Tree.rank($0, to: task, in: vault) < 2 }
        let used = task.body.repo == nil ? near.first { $0.body.machine != machine.alias && $0.body.repo != nil }?.body : task.body
        guard let from = used, let repo = from.repo else { return nil }
        let there = await origins(of: [repo], on: self.machine(from.machine))
        guard let origin = there.origins[repo] else { return nil }
        let name = (repo as NSString).lastPathComponent
        let places = candidates + [Start.abbreviate(repo, home: there.home), "\(Start.parent(of: candidates))/\(name)"]
        let here = await origins(of: places, on: machine)
        return places.first { here.origins[$0] == origin }
    }

    /// `$HOME` on `machine` and where each of `repos` that has an origin lives on the web.
    private static func origins(of repos: [String], on machine: Machine) async -> (home: String?, origins: [String: String]) {
        let asks = repos.map { "git -C \(shellPath($0)) remote get-url origin 2>/dev/null || echo" }
        let lines = (await machine.run((["echo \"$HOME\""] + asks).joined(separator: "; "))).out.components(separatedBy: "\n")
        guard lines.count > repos.count else { return (nil, [:]) }
        let found = zip(repos, lines.dropFirst()).compactMap { repo, line -> (String, String)? in
            let remote = line.trimmingCharacters(in: .whitespaces)
            return remote.isEmpty ? nil : (repo, Repo(remote: remote)?.web.absoluteString ?? remote)
        }
        return (lines[0], Dictionary(found, uniquingKeysWith: { first, _ in first }))
    }

    /// Gives a new Task a branch named by a model from its title, so starting work later asks
    /// for nothing; a slug of the title when no model answers.
    static func nameBranch(of task: Record, in vault: Vault) {
        Task {
            let user = user(on: vault.machine)
            let title = task.body.title ?? "task"
            let named = await suggestBranch(for: title, user: user, in: vault)
            var record = vault.records[task.id] ?? task
            guard record.body.branch?.hasSuffix("/") != false else { return }
            record.body.branch = named ?? branch(for: title, user: user)
            vault.write(record)
        }
    }

    private static func suggestBranch(for title: String, user: String, in vault: Vault) async -> String? {
        #if os(macOS)
        let key = try? String(contentsOfFile: NSHomeDirectory() + "/.openrouter_key", encoding: .utf8)
        #else
        let key = Optional((await vault.machine.run("cat ~/.openrouter_key")).out)
        #endif
        guard let key = key?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty,
              let url = URL(string: "https://openrouter.ai/api/v1/chat/completions") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let prompt = "Generate a branch name \(user)/... from natural language short task description: \(title). Reply with only the branch name"
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            // Left to think, Haiku can spend every token reasoning about a title and answer nothing.
            "model": "anthropic/claude-haiku-5.5", "max_tokens": 60, "reasoning": ["enabled": false],
            "messages": [["role": "user", "content": prompt]],
        ])
        struct Reply: Decodable {
            struct Choice: Decodable { struct Message: Decodable { let content: String }; let message: Message }
            let choices: [Choice]
        }
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let text = (try? JSONDecoder().decode(Reply.self, from: data))?.choices.first?.message.content else { return nil }
        let branch = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "`\"'")))
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/-_."))
        guard branch.hasPrefix(user + "/"), branch.count < 80, branch.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        return branch
    }

    /// The user sesh-mux's own branches are named for: the Mac's, or the Host's ssh user.
    static func user(on machine: Machine) -> String {
        #if os(macOS)
        return NSUserName()
        #else
        return machine.host?.user ?? "sesh"
        #endif
    }

    /// Starts a session's Agent again on its last Transcript: in the shell its Agent exited to,
    /// or in a fresh pane in its folder.
    static func resume(_ session: Record, of task: Record, in vault: Vault) async -> String? {
        guard let agent = session.body.agent.flatMap(Agent.init), let transcript = session.body.transcripts?.last else {
            return "Sesh holds no Transcript of this Agent session, so there is nothing to resume."
        }
        let machine = machine(session.body.machine)
        if let problem = await machine.prepare() { return problem }
        var pane = ""
        if let left = session.body.pane, case .found(let found) = await Mux.look(for: left, on: machine), found.agent == nil {
            pane = left
        } else {
            switch await self.pane(for: task, on: machine, label: agent.title, folder: session.body.path) {
            case .failure(let failure): return failure.message
            case .success(let value): pane = value.0.pane
            }
        }
        let name = Names.free(Names.slug("\(task.body.title ?? "task")-\(agent.rawValue)"), taken: await Mux.agentNames(on: machine))
        let config = agent == .claude ? claudeConfig(of: transcript) ?? claudeConfig(vault, on: machine) : nil
        if let problem = await machine.follower.start(
            agent, name: name, pane: pane, resuming: transcript, config: config,
            remote: remote(of: session, in: vault), bypass: bypass(of: session, in: vault),
            code: code(of: session, in: vault)) { return problem }
        var record = vault.records[session.id] ?? session
        (record.body.pane, record.body.name) = (pane, name)
        vault.write(record)
        return nil
    }

    /// Opens a file, or a folder to browse, in the Task as a Document, reusing the Tab if it is open already. A bare
    /// name is looked for among the files the Agent wrote, then in its folder, then in the folders
    /// the conversation named; the first that exists on the machine wins.
    static func open(_ path: String, from session: Record, wrote: [String], named: [String], in vault: Vault,
                     library: Library) async {
        guard let task = session.body.task else { return }
        let folder = session.body.path ?? "~"
        var absolute = path
        if !(path.hasPrefix("/") || path.hasPrefix("~/")) && !path.hasSuffix("/") {
            let near = (folder as NSString).appendingPathComponent(path)
            let candidates = wrote.filter { $0.hasSuffix("/" + path) } + [near] + Probe.folders(in: named).map { $0 + path }
            let found = await machine(session.body.machine).run(Probe.command(candidates)).out
            absolute = found.isEmpty ? near : found
        }
        #if os(macOS)
        if absolute.hasSuffix("/") { return library.openFiles(absolute, on: session.body.machine, in: task) }
        #endif
        let known = vault.children(.document, task: task)
            .first { $0.body.path == absolute && $0.body.machine == session.body.machine }
        let name = (absolute as NSString).lastPathComponent
        let document = known ?? vault.create(.document, .init(
            title: name + (absolute.hasSuffix("/") && name != "/" ? "/" : ""), task: task, machine: session.body.machine, path: absolute))
        library.open(.document(document.id), in: task)
    }

    /// Ends a Task at once: archived, still searchable, and its Tabs closed. Its machines are
    /// cleaned after, as `plan` says; what that cannot do waits for the user to retry.
    static func close(_ close: Close, as plan: Close.Plan, in vault: Vault, library: Library, discard: Bool) {
        var record = vault.records[close.task.id] ?? close.task
        record.body.archived = true
        vault.write(record)
        for tab in library.tabs[record.id] ?? [] { library.close(tab, in: record.id, confirmed: true) }
        if library.selection == record.id { library.selection = nil }
        finish(close, plan, discard: discard, library: library)
    }

    private static func finish(_ close: Close, _ plan: Close.Plan, discard: Bool, library: Library) {
        var close = close
        close.holdsPane = library.holdsPane
        Task { [close] in
            let failures = await close.perform(plan, discard: discard)
            guard !failures.isEmpty else { return }
            library.cleanupProblem = Library.CleanupProblem(
                message: "“\(close.task.body.title ?? "Task")” is closed, but not cleaned up.\n\n" + failures.map(\.message).joined(separator: "\n\n"),
                retry: { finish(close, plan, discard: discard, library: library) })
        }
    }
}

extension Close {
    init(_ task: Record, in vault: Vault) {
        self.init(task: task, sessions: vault.children(.session, task: task.id), runner: { TaskActions.machine($0) }, copy: vault.copier.copy)
    }
}
