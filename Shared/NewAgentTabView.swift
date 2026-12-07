import SwiftUI

/// A new Tab: a message box to write in at once, and under it what the Tab will be and where,
/// each a menu that starts the Agent again when it changes.
struct NewAgentTabView: View {
    @EnvironmentObject private var library: Library
    @Environment(\.flavour) private var flavour
    @ObservedObject var tab: NewAgentTab
    @StateObject private var field = PlainField()
    @State private var picking = false
    @State private var problem: String?

    private var agent: String { tab.agent.title }

    var body: some View {
        VStack(spacing: 0) {
            status
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            VStack(alignment: .leading, spacing: Metric.gap) {
                box
                choices
            }
            .padding(.horizontal, Metric.pad)
            .padding(.vertical, Metric.gap)
            .background(flavour(.mantle), ignoresSafeAreaEdges: .vertical)
        }
        .background(flavour(.base), ignoresSafeAreaEdges: .vertical)
        .onAppear(perform: appeared)
        .sheet(isPresented: $picking) {
            FolderPicker(machine: TaskActions.machine(tab.machine), start: tab.repo ?? tab.recents.first ?? "~", home: nil) { tab.repo = $0 }
        }
        .alert("Sesh could not open it", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(problem ?? "") }
    }

    @ViewBuilder private var status: some View {
        VStack(spacing: Metric.gap) {
            switch tab.state {
            case .starting:
                HStack(spacing: Metric.gap) {
                    ProgressView().controlSize(.small)
                    Text("Starting \(agent) in \(tab.place)")
                }
                if tab.sending != nil {
                    Text("Your message goes as soon as \(agent) is ready.").foregroundStyle(flavour(.overlay1))
                    Button("Edit It") { tab.unsend() }
                }
            case .ready: Text("\(agent) is ready in \(tab.place)")
            case .waiting: Text("\(agent) starts on a new branch of \(tab.place) when you send.")
            case .failed(let failure):
                Text("Sesh could not start \(agent) in \(tab.place)")
                Text(failure).font(.system(size: Metric.caption, design: .monospaced)).foregroundStyle(flavour(.subtext0)).textSelection(.enabled)
                Button("Try Again") { tab.warm() }
            }
        }
        .font(.ui(Metric.label))
        .foregroundStyle(flavour(.subtext0))
        .multilineTextAlignment(.center)
        .padding(Metric.wide)
    }

    /// A pasted image goes to the machine the Agent starts on, and its path into the message.
    private func appeared() {
        DispatchQueue.main.async { field.focus() }
        #if os(macOS)
        field.catchesTyping = true
        field.pasteImage = { [tab] data, ext, progress in
            let path = await TaskActions.machine(tab.machine).upload(data, ext: ext, progress: progress)
            if path == nil, !Task.isCancelled { problem = "Sesh could not upload the pasted image." }
            return path
        }
        #endif
    }

    private var box: some View {
        NewTabBox(tab: tab, outbox: tab.outbox, field: field, agent: agent)
    }

    /// What the Tab will be and where, in one row of menus, which scrolls on a narrow screen.
    private var choices: some View {
        TabChoices {
            Menu {
                ForEach(NewTab.offered.filter { $0 != .session }) { kind in
                    Button(kind.title) { become(kind) }
                }
            } label: { Label("Agent session", systemImage: "bubble.left.and.text.bubble.right") }
            Menu {
                ForEach(Agent.allCases) { agent in Button(agent.title) { tab.agent = agent } }
            } label: { Label(agent, systemImage: "sparkles") }
            if tab.machines.count > 1 {
                Menu {
                    ForEach(tab.machines) { machine in Button(machine.title) { tab.machine = machine.alias } }
                } label: { Label(TaskActions.machine(tab.machine).title, systemImage: "desktopcomputer") }
            }
            if !tab.scratchpad { folder }
            more
        }
        .disabled(tab.sending != nil)
    }

    private var folder: some View {
        Menu {
            ForEach(tab.recents, id: \.self) { repo in Button(repo) { tab.repo = repo } }
            Divider()
            Button("Choose a Folder…") { picking = true }
            Button("No Folder") { tab.repo = nil }
            Divider()
            Button("Clone a Repository…") {
                library.close(.new(tab.id), in: tab.task)
                NotificationCenter.default.post(name: .newTabSheet, object: tab.task)
            }
        } label: {
            Label(tab.repo.map { ($0 as NSString).lastPathComponent } ?? "No folder", systemImage: "folder")
        }
        .help(tab.repo ?? "The Agent works in the home folder")
    }

    private var more: some View {
        Menu {
            if tab.repo != nil { Toggle("New Branch of Its Own", isOn: $tab.parallel) }
            if tab.agent.asks {
                Toggle("Skip Permissions", isOn: Binding { tab.bypass ?? tab.vault.settings.body.bypass ?? true } set: { tab.bypass = $0 })
            }
            if tab.agent == .claude {
                let code = tab.code ?? tab.vault.settings.body.code ?? false
                Toggle("Code Mode", isOn: Binding { code } set: { tab.code = $0 })
                Toggle("Remote Control", isOn: Binding { !code && (tab.remote ?? tab.vault.settings.body.remote ?? true) } set: { tab.remote = $0 })
                    .disabled(code)
            }
        } label: { Image(systemName: "ellipsis.circle") }
        .help("More choices")
    }

    /// Turns the Tab into another kind, in its place, taking the warm Agent back.
    private func become(_ kind: NewTab) {
        guard let record = tab.record else { return }
        let (old, machine) = (TabItem.new(tab.id), tab.machine)
        tab.close()
        Task {
            guard let failed = await library.replace(old, with: kind, in: record, on: machine) else { return }
            problem = failed
            tab.warm()
        }
    }
}

/// The message box of a new Tab, observing its text apart from the Tab.
private struct NewTabBox: View {
    @Environment(\.flavour) private var flavour
    @ObservedObject var tab: NewAgentTab
    @ObservedObject var outbox: Outbox
    let field: PlainField
    let agent: String
    @State private var picking = false

    var body: some View {
        HStack(alignment: .bottom, spacing: Metric.gap) {
            #if os(iOS)
            if let link = TaskActions.machine(tab.machine).uploads {
                UploadButton(link: link) { picking = true }
            }
            #else
            PastedRing(uploads: field.pasted)
            #endif
            PlainText(field: field, text: $outbox.text, font: .systemFont(ofSize: Metric.title), lines: 12) { tab.send() }
                .overlay(alignment: .leading) {
                    if outbox.text.isEmpty {
                        Text("Message \(agent)").font(.ui(Metric.title)).foregroundStyle(flavour(.overlay0)).allowsHitTesting(false)
                    }
                }
                .disabled(tab.sending != nil)
                .padding(.horizontal, Metric.pad)
                .padding(.vertical, Metric.gap)
                .frame(minHeight: Metric.control)
                .background(flavour(.base), in: .rect(cornerRadius: Metric.control / 2))
                .foregroundStyle(flavour(.text))
            let empty = outbox.empty || tab.sending != nil
            Button { tab.send() } label: {
                Image.lucide("arrow-up", size: 18)
                    .foregroundStyle(flavour(.base))
                    .frame(width: Metric.control, height: Metric.control)
                    .background(flavour(.mauve).opacity(empty ? 0.4 : 1), in: .circle)
            }
            .buttonStyle(.plain)
            .disabled(empty)
            .help("Send")
        }
        #if os(iOS)
        .sheet(isPresented: $picking) {
            PhotoPicker { results in
                picking = false
                TaskActions.machine(tab.machine).uploads?.upload(results) { field.insertPaths($0) }
            }
            .ignoresSafeArea()
        }
        #endif
    }
}

/// A Tab's row of menus: borderless on the Mac, and on the phone a strip that scrolls sideways.
struct TabChoices<Content: View>: View {
    @Environment(\.flavour) private var flavour
    @ViewBuilder let content: Content

    var body: some View {
        let row = HStack(spacing: Metric.wide) {
            content
            Spacer()
        }
        .font(.ui(Metric.note))
        #if os(macOS)
        row.menuStyle(.borderlessButton).fixedSize().frame(maxWidth: .infinity, alignment: .leading)
        #else
        ScrollView(.horizontal, showsIndicators: false) { row.tint(flavour(.subtext0)) }
        #endif
    }
}

extension Library {
    /// Opens a Tab of `kind` for `task` on `machine` in the place of `old`; nil, or why it could not.
    func replace(_ old: TabItem, with kind: NewTab, in task: Record, on machine: String?) async -> String? {
        switch kind {
        case .session: return nil
        case .terminal:
            if let failed = await openTerminal(in: task, on: TaskActions.machine(machine)) { return failed }
        case .document:
            guard let vault = vault(of: task.id) else { return nil }
            let document = vault.create(.document, .init(title: "Untitled", text: "", task: task.id, edited: 0))
            open(.document(document.id), in: task.id)
        case .files:
            #if os(macOS)
            openFiles(nil, on: machine, in: task.id)
            #else
            return nil
            #endif
        }
        if let made = current[task.id], made != old { turn(old, into: made, in: task.id) }
        return nil
    }
}

extension Notification.Name {
    /// Asks the Task it names to show the New Tab sheet, for what the new Tab's menus leave out.
    static let newTabSheet = Notification.Name("newTabSheet")
}
