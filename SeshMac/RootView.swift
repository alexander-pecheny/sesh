import SwiftUI

/// Tasks on the left, the chosen Task's Tabs or the search results on the right.
struct RootView: View {
    @EnvironmentObject private var library: Library
    @StateObject private var search = Search()
    @FocusState private var searching: Bool
    @ObservedObject private var asking = Asking.shared
    @State private var commanding = false

    var body: some View {
        NavigationSplitView {
            Sidebar()
                .navigationSplitViewColumnWidth(min: 200, ideal: 260, max: 400)
        } detail: {
            if !search.query.trimmingCharacters(in: .whitespaces).isEmpty {
                SearchView(search: search)
            } else if let id = library.selection, let vault = library.vault(of: id), vault.records[id]?.kind == .task {
                TaskView(vault: vault, id: id).id(id)
            } else {
                Text(library.vaults.isEmpty ? "Add a Vault to keep Tasks in." : "Pick a Task")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .searchable(text: $search.query, placement: .toolbar, prompt: "Tasks, Journals, Documents, Conversations")
        .searchFocused($searching)
        .toolbar { ToolbarItem(placement: .primaryAction) { TransfersButton() } }
        .onSubmit(of: .search) { search.openFirst = true }
        .onReceive(NotificationCenter.default.publisher(for: .searchAll)) { _ in searching = true }
        .onReceive(NotificationCenter.default.publisher(for: .commandBar)) { _ in commanding = true }
        // Pinned near the top, as in Raycast, so the field stays put while the list below it grows and shrinks.
        .overlay(alignment: .top) {
            if commanding {
                ZStack(alignment: .top) {
                    Color.black.opacity(0.15).ignoresSafeArea().onTapGesture { commanding = false }
                    CommandBar { commanding = false }.padding(.top, Metric.control * 2)
                }
            }
        }
        // A Task picked in the sidebar is what the user wants to see, not the results.
        .onChange(of: library.selection) { if library.selection != nil { search.query = "" } }
        .onAppear { search.library = library }
        .reportsCleanup(library)
        .background { if let link = asking.link { Questions(link: link) } }
        // A socket from before sleep may be dead without TCP knowing yet.
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in Machine.redial() }
        #if DEBUG
        // `-newtask TITLE` makes a Task in the first Vault, as the New Task sheet does.
        .task {
            guard let title = UserDefaults.standard.string(forKey: "newtask") else { return }
            for _ in 0..<40 where library.vaults.first?.online != true { try? await Task.sleep(for: .milliseconds(500)) }
            if let vault = library.vaults.first { library.newTask(title, in: vault, parent: nil) }
        }
        #endif
    }
}
