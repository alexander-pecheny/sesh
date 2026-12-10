import SwiftUI

/// Under an Agent session, as under a new Tab: what the Tab is and where, a menu each. Every
/// change stops the Agent, so turning the Tab into another kind, or moving a busy Agent, asks first.
struct SessionBar: View {
    enum Change: Hashable {
        case kind(NewTab)
        case machine(Machine)
        case folder(String)
    }

    @EnvironmentObject private var library: Library
    @Environment(\.flavour) private var flavour
    @ObservedObject var vault: Vault
    let session: Record
    let conversation: Conversation?
    @State private var asked: Change?
    @State private var working = false
    @State private var problem: String?
    @State private var picking = false

    private var here: Machine { TaskActions.machine(session.body.machine) }
    private var task: Record? { session.body.task.flatMap { vault.records[$0] } }
    private var agent: String { session.body.agent.flatMap(Agent.init)?.title ?? "The Agent" }

    var body: some View {
        TabChoices {
            Menu {
                ForEach(NewTab.offered.filter { $0 != .session }) { kind in Button(kind.title) { asked = .kind(kind) } }
            } label: { Label("Agent session", systemImage: "bubble.left.and.text.bubble.right") }
            if let task, TaskActions.machines(for: task, in: vault).count > 1 {
                Menu {
                    ForEach(TaskActions.machines(for: task, in: vault)) { machine in
                        Button(machine.title) { ask(.machine(machine)) }.disabled(machine == here)
                    }
                } label: { Label(here.title, systemImage: "desktopcomputer") }
            }
            if let task { folder(of: task) }
            if let conversation { ModelButton(conversation: conversation) }
            if working { ProgressView().controlSize(.small) }
        }
        .disabled(working)
        .padding(.horizontal, Metric.pad)
        .padding(.bottom, Metric.gap)
        .background(flavour(.mantle))
        .confirmationDialog(question, isPresented: Binding(get: { asked != nil }, set: { if !$0 { asked = nil } }), titleVisibility: .visible) {
            Button(asked.map { if case .kind = $0 { "Close and Open" } else { "Move" } } ?? "", role: .destructive) {
                if let asked { run(asked) }
            }
        } message: { Text(warning) }
        .sheet(isPresented: $picking) {
            FolderPicker(machine: here, start: session.body.path ?? "~", home: nil) { ask(.folder($0)) }
        }
        .alert("Sesh could not do it", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(problem ?? "") }
    }

    private var question: String {
        switch asked {
        case .kind(let kind): "Close this Agent session and open \(kind.title) in its place?"
        case .machine(let machine): "Move this Agent session to \(machine.title)?"
        case .folder(let folder): "Move this Agent session to \((folder as NSString).lastPathComponent)?"
        case nil: ""
        }
    }

    private var warning: String {
        switch asked {
        case .machine(let machine): "\(agent) is working. It stops, and starts again on \(machine.title) from its Transcript."
        case .folder(let folder): "\(agent) is working. It stops, and starts again in \(folder) from its Transcript."
        default: "\(agent) stops. Its Conversation stays in the Task, to reopen and resume later."
        }
    }

    private func folder(of task: Record) -> some View {
        let path = session.body.path
        return Menu {
            ForEach(TaskActions.recentRepos(for: task, on: session.body.machine, home: nil, in: vault, library: library).filter { $0 != path },
                    id: \.self) { repo in Button(repo) { ask(.folder(repo)) } }
            Divider()
            Button("Choose a Folder…") { picking = true }
        } label: {
            Label(path.map { ($0 as NSString).lastPathComponent } ?? "Home folder", systemImage: "folder")
        }
        .help(path ?? "")
    }

    /// An idle Agent moves at once.
    private func ask(_ change: Change) {
        if let mark = library.mark(of: session), mark >= .background { asked = change } else { run(change) }
    }

    private func run(_ change: Change) {
        guard let task else { return }
        working = true
        Task {
            if library.holdsPane(session) { await library.end(session) }
            switch change {
            case .kind(let kind): problem = await library.replace(.session(session.id), with: kind, in: task, on: session.body.machine)
            case .machine(let machine): await library.resume(vault.records[session.id] ?? session, as: .on(machine))
            case .folder(let folder): await library.resume(vault.records[session.id] ?? session, as: .here, in: folder)
            }
            working = false
        }
    }
}

/// The machine a Terminal runs on, a menu that moves it to another, ending its shell.
struct TerminalBar: View {
    @EnvironmentObject private var library: Library
    @Environment(\.flavour) private var flavour
    @ObservedObject var vault: Vault
    let task: Record
    let terminal: Record
    @State private var asked: Machine?
    @State private var moving = false
    @State private var problem: String?
    @State private var picking = false

    private var here: Machine { TaskActions.machine(terminal.body.machine) }

    var body: some View {
        TabChoices {
            Menu {
                ForEach(TaskActions.machines(for: task, in: vault)) { machine in
                    Button(machine.title) { ask(machine) }.disabled(machine == here)
                }
            } label: { Label(here.title, systemImage: "desktopcomputer") }
            .disabled(moving)
            .help(terminal.body.path ?? "")
            if moving { ProgressView().controlSize(.small) }
        }
        .padding(.horizontal, Metric.pad)
        .padding(.vertical, Metric.gap)
        .background(flavour(.mantle))
        .confirmationDialog("Move this Terminal to \(asked?.title ?? "")?", isPresented: Binding(get: { asked != nil }, set: { if !$0 { asked = nil } }), titleVisibility: .visible) {
            Button("Move", role: .destructive) { if let asked { move(to: asked) } }
        } message: { Text("The program running in this Terminal stops with its shell.") }
        .alert("Sesh could not move it", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(problem ?? "") }
    }

    /// A shell with nothing running in it moves at once; otherwise the user says so first.
    private func ask(_ machine: Machine) {
        guard let pane = terminal.body.pane else { return move(to: machine) }
        Task {
            if await Mux.bare(pane, on: here) { move(to: machine) } else { asked = machine }
        }
    }

    private func move(to machine: Machine) {
        moving = true
        Task {
            problem = await library.moveTerminal(terminal.id, to: machine, in: task)
            moving = false
        }
    }
}
