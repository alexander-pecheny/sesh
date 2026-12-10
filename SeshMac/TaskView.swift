import SwiftUI

/// One Task: its Tabs in a strip, the Journal always first.
struct TaskView: View {
    @EnvironmentObject private var library: Library
    @ObservedObject var vault: Vault
    let id: String

    private var tabs: [TabItem] { [.journal] + (library.tabs[id] ?? []) }
    private var current: TabItem { library.current[id] ?? .journal }
    private var sessions: [String] { tabs.compactMap { if case .session(let session) = $0 { session } else { nil } } }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(tabs) { tab in
                    TabButton(vault: vault, task: id, tab: tab, selected: tab == current)
                }
                ForEach(library.starting[id] ?? []) { pending in
                    HStack(spacing: Metric.tiny) {
                        ProgressView().controlSize(.small)
                        Text("Starting \(pending.agent.title)…").lineLimit(1)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Metric.pad)
                    .help("Starting \(pending.agent.title) on \(pending.machine)")
                }
                if let task = vault.records[id] {
                    NewTabButton(vault: vault, task: task) { opening in
                        if opening { ProgressView().controlSize(.small) } else { Image(systemName: "plus") }
                    }
                    .buttonStyle(.borderless)
                    .fixedSize()
                    .padding(.horizontal, Metric.gap)
                    .help("New Tab (⌘T)")
                    // A menu item takes one shortcut, so the browsers' Control-Tab pair lives here.
                    .background {
                        Button("") { library.cycle(by: 1) }.keyboardShortcut(.tab, modifiers: .control).hidden()
                        Button("") { library.cycle(by: -1) }.keyboardShortcut(.tab, modifiers: [.control, .shift]).hidden()
                    }
                }
                Spacer()
                if case .session(let session) = current, let record = vault.records[session], library.showsPane(record) {
                    FaceSwitch(session: session).padding(.horizontal, Metric.gap)
                }
                if let task = vault.records[id], let worktree = current.worktree(of: task, in: vault) {
                    Label("\(worktree.branch) on \(TaskActions.machine(worktree.machine).title)", systemImage: "arrow.triangle.branch")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        .help(worktree.path)
                        .contextMenu {
                            Button("Copy Branch Name") { Pasteboard.copy(worktree.branch) }
                            Button("Copy Worktree Path") { Pasteboard.copy(worktree.path) }
                            if worktree.machine == nil {
                                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: worktree.path)]) }
                            }
                        }
                }
            }
            .padding(.horizontal, Metric.gap)
            .frame(height: 34)
            .background(.bar)
            Divider()
            TabContent(vault: vault, task: id, tab: current)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle(vault.records[id]?.body.title ?? "Task")
        .task(id: sessions) { await library.prewatch(sessions, in: vault) }
        .confirmsClosing(library)
        .confirmsEnding(library)
        #if DEBUG
        // `-start claude` starts an Agent session in the chosen Task, for tests with no menus.
        .task {
            if UserDefaults.standard.bool(forKey: "close") {
                for _ in 0..<40 where vault.records[id] == nil || !vault.online { try? await Task.sleep(for: .milliseconds(500)) }
                if let task = vault.records[id] {
                    let close = Close(task, in: vault)
                    TaskActions.close(close, as: await close.plan(), in: vault, library: library, discard: false)
                }
            }
            if UserDefaults.standard.string(forKey: "start") == "terminal" {
                for _ in 0..<40 where vault.records[id] == nil || !vault.online { try? await Task.sleep(for: .milliseconds(500)) }
                if let task = vault.records[id], let problem = await library.openTerminal(in: task, on: TaskActions.machines(for: task, in: vault)[0]) {
                    Ghostty.logger.error("terminal failed: \(problem, privacy: .public)")
                }
            }
            guard let agent = UserDefaults.standard.string(forKey: "start").flatMap(Agent.init) else { return }
            for _ in 0..<40 where vault.records[id] == nil || !vault.online { try? await Task.sleep(for: .milliseconds(500)) }
            guard let task = vault.records[id] else { return }
            library.start(agent, for: task, on: TaskActions.machines(for: task, in: vault)[0],
                          repo: UserDefaults.standard.string(forKey: "repo")) { Ghostty.logger.error("start failed: \($0, privacy: .public)") }
        }
        #endif
    }
}

private struct TabButton: View {
    @EnvironmentObject private var library: Library
    @ObservedObject var vault: Vault
    let task: String
    let tab: TabItem
    let selected: Bool
    @State private var naming: Sidebar.Naming?

    var body: some View {
        HStack(spacing: Metric.tiny) {
            Button { library.open(tab, in: task) } label: {
                Label(title, systemImage: tab.icon(in: vault)).lineLimit(1).contentShape(.rect)
                    .foregroundStyle(session.map(library.ended) == true ? .secondary : .primary)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(shortcut)
            if case .session(let id) = tab, let session = vault.records[id] { MarkView(mark: library.mark(of: session)) }
            if tab != .journal {
                Button { library.close(tab, in: task) } label: { Image(systemName: "xmark").imageScale(.small) }
                    .buttonStyle(.borderless)
                    .help("Close Tab (⌘W)")
            }
        }
        .padding(.horizontal, Metric.pad)
        .padding(.vertical, Metric.tiny)
        .background(selected ? Color.primary.opacity(0.1) : .clear, in: .rect(cornerRadius: 6))
        // A session or Document Tab can be dropped on another Task in the sidebar.
        .draggable(tab.record ?? "")
        .sheet(item: $naming) { NameSheet(naming: $0) }
        .contextMenu {
            TabMenuItems(vault: vault, task: task, tab: tab) { naming = .init(goal: .rename($0), vault: vault, parent: nil) }
        }
    }

    private var session: Record? {
        if case .session(let id) = tab { vault.records[id] } else { nil }
    }

    /// A Preview is named by the file it shows, in italics as an editor marks a Tab not kept.
    private var title: String {
        guard case .preview(let files) = tab, let path = library.previews[files]?.path else { return tab.title(in: vault) }
        return (path as NSString).lastPathComponent
    }

    /// Command-1 is always the Journal; the others follow in order up to nine.
    private var shortcut: KeyboardShortcut? {
        let index = [TabItem.journal] + (library.tabs[task] ?? [])
        guard let position = index.firstIndex(of: tab), position < 9 else { return nil }
        return KeyboardShortcut(KeyEquivalent(Character("\(position + 1)")))
    }
}

/// What the current Tab shows, apart so the Task view stays simple to type-check.
private struct TabContent: View {
    @EnvironmentObject private var library: Library
    @ObservedObject var vault: Vault
    let task: String
    let tab: TabItem

    var body: some View {
        switch tab {
        case .journal: JournalView(vault: vault, task: task)
        case .session(let session): SessionTab(vault: vault, id: session).id(session)
        case .document(let document):
            if let record = vault.records[document], record.body.kind == "files" || record.body.path?.hasSuffix("/") == true {
                FilesView(model: FilesModel.of(document, in: vault), task: task).id(document)
            } else {
                DocumentTab(document: library.document(document, in: vault)).id(document)
            }
        case .new(let id):
            if let new = library.newTabs[id] { NewAgentTabView(tab: new).id(id) }
        case .preview(let files):
            if let preview = library.previews[files] {
                DocumentTab(document: preview, keep: { library.keepPreview(of: files, in: task) }).id(ObjectIdentifier(preview))
            }
        case .subagent(let session, let path, let title):
            if let record = vault.records[session] {
                ConversationView(conversation: library.subagentConversation(path: path, of: record), title: title, fresh: false)
                    .frame(minWidth: 420, maxWidth: .infinity, minHeight: 300, maxHeight: .infinity)
                    .id(path)
            }
        case .found(let machine, let path, let agent, let title):
            if let agent = Agent(rawValue: agent) {
                ConversationView(conversation: library.foundConversation(path, agent: agent, on: machine), title: title, fresh: false,
                                 resume: { await library.resume(found: tab, in: task, as: $0) },
                                 elsewhere: library.machines.filter { $0.alias != machine },
                                 ended: "Found on \(TaskActions.machine(machine).title), in no Task.")
                    .frame(minWidth: 420, maxWidth: .infinity, minHeight: 300, maxHeight: .infinity)
                    .id(path)
            }
        case .terminal(let terminal):
            if let record = vault.records[terminal], let pane = record.body.pane {
                VStack(spacing: 0) {
                    PaneView(key: terminal, pane: pane, machine: TaskActions.machine(record.body.machine)) {
                        library.close(.terminal(terminal), in: task, confirmed: true)
                    }
                    if let owner = vault.records[task], TaskActions.machines(for: owner, in: vault).count > 1 {
                        TerminalBar(vault: vault, task: owner, terminal: record)
                    }
                }
                .id(terminal)
            }
        }
    }
}

/// A sesh-mux pane's own screen, attached; it attaches again after its connection drops.
private struct PaneView: View {
    @EnvironmentObject private var library: Library
    let key: String
    let pane: String
    let machine: Machine
    let gone: () -> Void
    @State private var surface: Ghostty.TerminalSurface?
    @State private var attempt = 0

    var body: some View {
        Group {
            if let surface = surface ?? library.terminals.surfaces[key] {
                Ghostty.Terminal(view: surface).id(ObjectIdentifier(surface))
            } else {
                ProgressView()
            }
        }
        .task(id: attempt) {
            surface = await library.surface(for: key, pane: pane, on: machine, gone: gone)
        }
        .onReceive(library.objectWillChange) { _ in
            // The cached view went when its attach ended; fetch a new one.
            DispatchQueue.main.async { if surface != nil, !library.attached(key) { surface = nil; attempt += 1 } }
        }
    }
}

/// An Agent session of the Task: its Conversation, or its own terminal for menus and
/// pickers the chat cannot show.
private struct SessionTab: View {
    @EnvironmentObject private var library: Library
    @ObservedObject var vault: Vault
    let id: String
    @State private var conversation: Conversation?

    private var terminal: Bool { library.terminalFace.contains(id) }

    var body: some View {
        // The Conversation stays laid out under the terminal, so coming back costs no layout.
        VStack(spacing: 0) {
            ZStack {
                if let conversation, let session = vault.records[id] {
                    let resumable = conversation.pane == nil && library.resumable(session)
                    ConversationView(conversation: conversation, title: session.body.title ?? "Agent session", fresh: false, hidden: terminal,
                                     resume: resumable ? { await library.resume(session, as: $0) } : nil,
                                     resuming: library.isResuming(session),
                                     elsewhere: library.machines.filter { $0.alias != session.body.machine })
                        .id(ObjectIdentifier(conversation))
                        .opacity(terminal ? 0 : 1)
                        .allowsHitTesting(!terminal)
                } else {
                    ProgressView()
                }
                if terminal, let session = vault.records[id], let pane = session.body.pane {
                    PaneView(key: "session:" + id, pane: pane, machine: TaskActions.machine(session.body.machine)) {
                        library.terminalFace.remove(id)
                    }
                }
            }
            if let session = vault.records[id] { SessionBar(vault: vault, session: session, conversation: conversation) }
        }
        .frame(minWidth: 420, maxWidth: .infinity, minHeight: 300, maxHeight: .infinity)
        .loadsConversation($conversation, of: id, in: vault, library: library)
    }
}

/// Whether an Agent session's Tab shows its Conversation or its own terminal, quiet as the
/// Tabs beside it: the chosen face is only a shade lighter.
private struct FaceSwitch: View {
    @EnvironmentObject private var library: Library
    let session: String

    private var terminal: Bool { library.terminalFace.contains(session) }

    var body: some View {
        HStack(spacing: 2) {
            face("Chat", selected: !terminal) { library.terminalFace.remove(session) }
            face("Terminal", selected: terminal) { library.terminalFace.insert(session) }
        }
        .padding(2)
        .background(Color.primary.opacity(0.05), in: .capsule)
        .background {
            Button("") { if terminal { library.terminalFace.remove(session) } else { library.terminalFace.insert(session) } }
                .keyboardShortcut("t", modifiers: [.command, .shift])
                .hidden()
        }
        .help("Switch between the chat and the Agent's own terminal (⇧⌘T)")
    }

    private func face(_ title: String, selected: Bool, choose: @escaping () -> Void) -> some View {
        Button(action: choose) {
            Text(title)
                .font(.ui(Metric.caption))
                .foregroundStyle(selected ? .primary : .secondary)
                .padding(.horizontal, Metric.pad)
                .padding(.vertical, 1)
                .background(selected ? Color.primary.opacity(0.12) : .clear, in: .capsule)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
    }
}
