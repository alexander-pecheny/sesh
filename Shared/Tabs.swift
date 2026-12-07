import Foundation

/// One Tab of a Task. Sessions and Documents are records; a Terminal lives only while open.
enum TabItem: Hashable, Identifiable, Codable {
    case journal
    case session(String)
    case document(String)
    /// A shell in a sesh-mux pane, recorded in the Vault so it reopens after a restart.
    case terminal(String)
    /// A Claude subagent's own Transcript, read-only, opened from its parent's Conversation.
    case subagent(session: String, path: String, title: String)
    /// A Transcript search found on a machine outside every Vault, read-only until resumed.
    case found(machine: String?, path: String, agent: String, title: String)
    /// The file a Files Tab, named by its record, last opened, on the Mac only until it is kept.
    case preview(String)
    /// A Tab before its first message, on this device only (NewAgentTab), kept with its text across restarts.
    case new(String)

    var id: Self { self }

    var preview: Bool { if case .preview = self { true } else { false } }

    /// Whether the Tab shows a Conversation.
    var conversation: Bool {
        switch self {
        case .session, .subagent, .found: true
        default: false
        }
    }

    /// Whether the Tab reopens after a restart; a Preview holds only what this run made.
    var kept: Bool { !preview }

    /// The Agent session or Document shown, the only Tabs that can move to another Task.
    var record: String? {
        switch self {
        case .session(let id), .document(let id): id
        case .journal, .terminal, .subagent, .found, .preview, .new: nil
        }
    }

    /// Whether every device shows the Tab; a subagent's or a found Transcript's is opened on one device.
    var shared: Bool {
        switch self {
        case .subagent, .found, .preview, .new: false
        default: true
        }
    }

    /// A Terminal or a file on the Mac, which the phone cannot reach.
    @MainActor
    func onMac(in vault: some Records) -> Bool {
        switch self {
        case .terminal(let id): vault.records[id].map { $0.body.machine == nil } ?? false
        case .document(let id): vault.records[id].map { $0.body.machine == nil && $0.body.path != nil } ?? false
        case .found(let machine, _, _, _): machine == nil
        case .preview: true
        case .journal, .session, .subagent, .new: false
        }
    }

    @MainActor
    func icon(in vault: some Records) -> String {
        switch self {
        case .journal: "book"
        case .session: "bubble.left.and.text.bubble.right"
        case .document(let id):
            vault.records[id]?.body.kind == "files" ? "rectangle.split.2x1"
                : vault.records[id]?.body.path?.hasSuffix("/") == true ? "folder" : "doc.text"
        case .terminal: "terminal"
        case .subagent: "person.2"
        case .found: "bubble.left.and.text.bubble.right"
        case .preview: "eye"
        case .new: "plus.bubble"
        }
    }

    /// A Worktree as the Task's header names it.
    struct Worktree: Equatable {
        let branch: String
        let machine: String?
        let path: String
    }

    /// The Worktree the Tab works in: an Agent session's or a Terminal's own, the Task's main one
    /// for the rest. Nil when that folder is no Worktree Sesh knows the branch of.
    @MainActor
    func worktree(of task: Record, in vault: some Records) -> Worktree? {
        let main = task.body
        let own: Record.Body
        switch self {
        case .session(let id), .terminal(let id), .subagent(let id, _, _):
            guard let record = vault.records[id] else { return nil }
            own = record.body
        case .journal, .document: own = main
        case .found, .preview, .new: return nil
        }
        guard let path = own.path else { return nil }
        let branch = own.branch ?? (own.machine == main.machine && path == main.path ? main.branch : nil)
        return branch.map { Worktree(branch: $0, machine: own.machine, path: path) }
    }
}

/// What a Tab's context menu offers, by what the Tab shows.
@MainActor
struct TabMenu {
    /// The Agent session or Document, to rename or move to one of `targets`.
    let record: Record?
    let targets: [Record]
    /// A Document's path, to copy.
    let path: String?
    let closes: Bool
    /// An ended Agent session, to resume.
    let resume: Record?
    /// A running Agent session, to close with its Tab.
    let end: Record?
    /// A Claude or Codex session, settled enough to switch whether it asks permission.
    let permissions: Record?

    init(_ tab: TabItem, in vault: some Records, life: (Record) -> Panes.Life) {
        record = tab.record.flatMap { vault.records[$0] }
        targets = record.map { Tree.moveTargets(for: $0, in: vault) } ?? []
        path = record?.kind == .document ? record?.body.path : nil
        closes = tab != .journal
        let session = record?.kind == .session ? record : nil
        resume = session.flatMap { life($0) == .ended ? $0 : nil }
        end = session.flatMap {
            switch life($0) {
            case .running, .starting: $0
            case .unknown, .resuming, .ended: nil
            }
        }
        permissions = session.flatMap {
            guard $0.body.agent.flatMap(Agent.init)?.asks == true else { return nil }
            switch life($0) {
            case .running, .ended: return $0
            case .unknown, .starting, .resuming: return nil
            }
        }
    }

    var endTitle: String { "Close Tab and \(endOnlyTitle)" }
    var endOnlyTitle: String { "End \(end?.body.agent.flatMap(Agent.init)?.title ?? "Agent") Session" }
}

/// What the New Tab sheet opens.
enum NewTab: String, CaseIterable, Identifiable {
    case session, terminal, document, files

    var id: Self { self }

    /// Files is a Mac Tab only, and on the Mac it opens Documents too.
    static var offered: [NewTab] {
        #if os(macOS)
        [.session, .terminal, .files]
        #else
        [.session, .terminal, .document]
        #endif
    }

    var title: String {
        switch self {
        case .session: "Agent session"
        case .terminal: "Terminal"
        case .document: "Document"
        case .files: "Files"
        }
    }

    /// What a new Tab of `task` offers first, after its nearest Agent session or Terminal: the
    /// Task's own latest, else its folder's, else its Vault's.
    @MainActor
    static func last(of task: Record, among actions: [Record], in vault: some Records) -> (tab: NewTab, agent: Agent) {
        let nearest = Tree.nearest(actions, to: task, in: vault)
        let agent = nearest.lazy.compactMap { $0.body.agent.flatMap(Agent.init) }.first ?? .claude
        return (nearest.first?.kind == .tab ? .terminal : .session, agent)
    }
}

/// Every Agent session and Document a Task has had, to reopen.
@MainActor
struct ReopenMenu {
    struct Section: Hashable {
        let title: String
        let items: [Item]
    }

    struct Item: Hashable {
        let title: String
        let tab: TabItem
    }

    let sections: [Section]

    init(task: String, in vault: some Records, ended: (Record) -> Bool, reachable: (Record) -> Bool = { _ in true }) {
        let sessions = vault.children(.session, task: task).filter { $0.body.unsent == nil }
            .sorted { ($0.body.position ?? 0) < ($1.body.position ?? 0) }
        let reopen = { (title: String, records: [Record]) in
            Section(title: title, items: records.map { record in
                Item(title: record.body.title ?? (record.kind == .session ? "Agent session" : "Untitled"),
                     tab: record.kind == .session ? .session(record.id) : .document(record.id))
            })
        }
        let documents = vault.children(.document, task: task).sorted { ($0.body.title ?? "") < ($1.body.title ?? "") }
        sections = [reopen("Running Agent sessions", sessions.filter { !ended($0) && reachable($0) }),
                    reopen("Ended Agent sessions", sessions.filter(ended)),
                    reopen("On machines Sesh cannot reach", sessions.filter { !ended($0) && !reachable($0) }),
                    reopen("Documents", documents)]
            .filter { !$0.items.isEmpty }
    }
}

/// A Task's open Tabs, kept in one record of its Vault so every device shows the same ones.
@MainActor
enum Strip {
    static func id(of task: String) -> String { "strip-" + task }

    static func tabs(of task: String, in vault: some Records) -> [TabItem]? {
        vault.records[id(of: task)].flatMap { $0.deleted ? nil : $0.body.tabs }
    }

    /// Records `tabs` for the Task unless the Vault already holds them.
    static func keep(_ tabs: [TabItem], of task: String, in vault: some Records) {
        let shared = tabs.filter(\.shared)
        guard Self.tabs(of: task, in: vault) != shared, vault.records[id(of: task)] != nil || !shared.isEmpty else { return }
        vault.write(Record(id: id(of: task), kind: .tab, body: .init(task: task, kind: "strip", tabs: shared)))
    }

    /// The strip after another device changed it: its Tabs, then the ones only this device has.
    static func merge(_ tabs: [TabItem], into local: [TabItem]) -> [TabItem] {
        tabs + local.filter { !$0.shared }
    }
}
