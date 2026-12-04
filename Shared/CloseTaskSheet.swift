import SwiftUI

/// What closing one or more Tasks will do, said before it is done; uncommitted work in any
/// Worktree it removes must be given up explicitly.
struct CloseTaskSheet: View {
    struct Item: Identifiable {
        let vault: Vault
        let task: Record
        var id: String { task.id }
    }

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: Library
    let items: [Item]
    @State private var plans: [String: Close.Plan] = [:]
    @State private var discard = false

    init(vault: Vault, task: Record) { items = [.init(vault: vault, task: task)] }
    init(_ items: [Item]) { self.items = items }

    private var dirty: [Close.Worktree] { items.compactMap { plans[$0.id] }.flatMap(\.dirty) }
    private var ready: Bool { plans.count == items.count && (dirty.isEmpty || discard) }
    private var action: String { items.count == 1 ? "Close Task" : "Close \(items.count) Tasks" }

    var body: some View {
        #if os(macOS)
        Form { sections }
            .formStyle(.grouped)
            .frame(width: 460)
            .frame(maxHeight: 640)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button(action, role: .destructive, action: close).disabled(!ready) }
            }
            .task { await plan() }
        #else
        SheetForm(title: action, action: "Close", role: .destructive, enabled: ready, working: false, perform: close) { sections }
            .task { await plan() }
        #endif
    }

    @ViewBuilder private var sections: some View {
        ForEach(items) { item in
            Section(item.task.body.title ?? "Task") {
                if let plan = plans[item.id] {
                    Text(plan.sessions.count == 1 ? "Stops its Agent session." : "Stops its \(plan.sessions.count) Agent sessions.")
                    ForEach(plan.removed) {
                        Text("Removes the Worktree at \($0.path) on \($0.place)" + ($0.branch.map { "; the branch \($0) stays." } ?? "."))
                    }
                } else {
                    HStack { ProgressView().controlSize(.small); Text("Looking for uncommitted work…") }
                }
            }
        }
        Section {
            Text(items.count == 1 ? "Archives the Task. Its Journal, Documents and Conversations stay searchable."
                 : "Archives the Tasks. Their Journals, Documents and Conversations stay searchable.")
        }
        ForEach(dirty) { worktree in
            Section("Uncommitted changes in \(worktree.path)") {
                Text(worktree.uncommitted).font(.system(size: Metric.small, design: .monospaced)).textSelection(.enabled)
            }
        }
        if !dirty.isEmpty {
            Section { Toggle("Discard them", isOn: $discard) }
        }
    }

    private func plan() async {
        await withTaskGroup(of: (String, Close.Plan).self) { group in
            for item in items {
                let close = Close(item.task, in: item.vault)
                group.addTask { (item.id, await close.plan()) }
            }
            for await (id, plan) in group { plans[id] = plan }
        }
    }

    private func close() {
        for item in items {
            guard let plan = plans[item.id] else { continue }
            TaskActions.close(Close(item.task, in: item.vault), as: plan, in: item.vault, library: library, discard: discard)
        }
        dismiss()
    }
}
