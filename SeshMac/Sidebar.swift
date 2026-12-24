import Combine
import SwiftUI
import UniformTypeIdentifiers

/// The Vaults, each a tree of folders and Tasks in the order the user put them.
struct Sidebar: View {
    @EnvironmentObject private var library: Library
    @State private var adding = false
    @State private var naming: Naming?
    @State private var closing: Closing?
    @State private var configuring: Vault?
    @State private var moving: Vault?
    /// The order of the Tasks, kept while the pointer is over them.
    @State private var order: [String: Int] = [:]
    @State private var leaving: Task<Void, Never>?
    /// The Tasks picked to close together, while the sidebar is in Select mode.
    @State private var picked: Set<String>?
    /// The Task last clicked in Select mode, where a Shift-click's span starts.
    @State private var anchor: String?
    /// A folder or Task the ⌘K bar went to, lit up for a moment.
    @State private var revealed: String?
    @State private var table = SidebarTable()

    struct Closing: Identifiable {
        let id = UUID()
        let items: [CloseTaskSheet.Item]
    }

    /// What the name sheet is for.
    struct Naming: Identifiable {
        enum Goal { case task, folder, rename(Record) }
        let id = UUID()
        let goal: Goal
        let vault: Vault
        let parent: String?

        var title: String {
            switch goal {
            case .task: "New Task"
            case .folder: "New Folder"
            case .rename: "Rename"
            }
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            List(selection: selection) {
                ForEach(library.vaults) { vault in
                    VaultSection(vault: vault, naming: $naming, configuring: $configuring, moving: $moving)
                }
                UnfiledSection(title: "On this Mac", items: library.unfiled[""] ?? [])
            }
            .background(TableFinder(table: table))
            .onReceive(changes) { table.settle() }
            .onChange(of: library.selection, initial: true) { table.open() }
            .onReceive(NotificationCenter.default.publisher(for: .reveal)) { note in
                guard let id = note.object as? String else { return }
                revealed = id
                table.scrolledByUser(for: 1)
                Task {
                    // The folders it sits in unfold first.
                    try? await Task.sleep(for: .milliseconds(100))
                    withAnimation { proxy.scrollTo(id, anchor: .center) }
                    try? await Task.sleep(for: .seconds(1.5))
                    if revealed == id { withAnimation { revealed = nil } }
                }
            }
        }
        .listStyle(.sidebar)
        .environment(\.revealed, revealed)
        .environment(\.taskOrder, order)
        .environment(\.picked, picked)
        .onExitCommand { picked = nil }
        .onHover { inside in
            leaving?.cancel()
            if inside {
                if order.isEmpty { order = library.order() }
            } else {
                // A pointer resting on the edge would otherwise reorder the list at every twitch.
                leaving = Task {
                    try? await Task.sleep(for: .seconds(1))
                    if !Task.isCancelled {
                        table.reordering.send()
                        order = [:]
                    }
                }
            }
        }
        #if DEBUG
        // A hidden window draws no translucent material, so a snapshot needs a solid one.
        .scrollContentBackground(UserDefaults.standard.string(forKey: "snapshot") == nil ? .automatic : .hidden)
        #endif
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack {
                if let picked {
                    Text(picked.isEmpty ? "Pick Tasks to close" : "\(picked.count) picked").foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") { self.picked = nil }
                    Button("Close…", action: closePicked).disabled(picked.isEmpty)
                } else {
                    Button { adding = true } label: { Label("Add Vault", systemImage: "plus") }
                    Spacer()
                    Button { fold(false) } label: { Image(systemName: "rectangle.compress.vertical") }.help("Collapse All")
                    Button { fold(true) } label: { Image(systemName: "rectangle.expand.vertical") }.help("Expand All")
                    Button { picked = [] } label: { Image(systemName: "checklist") }.help("Select Tasks to Close")
                }
            }
            .buttonStyle(.borderless)
            .padding(Metric.gap)
            .background(.bar)
            .overlay(alignment: .top) { Divider() }
        }
        .sheet(isPresented: $adding) { AddVault() }
        .sheet(item: $naming) { naming in
            NameSheet(naming: naming)
        }
        .sheet(item: $closing, onDismiss: keepOpenPicks) { CloseTaskSheet($0.items) }
        .sheet(item: $configuring) { VaultSettingsSheet(vault: $0) }
        .sheet(item: $moving) { MoveVaultSheet(vault: $0) }
        .environment(\.closeTask) { closing = Closing(items: [.init(vault: $0, task: $1)]) }
        .onDeleteCommand {
            if picked != nil { return closePicked() }
            guard let id = library.selection, let vault = library.vault(of: id), let task = vault.records[id],
                  task.kind == .task, task.body.archived != true, !task.scratchpad else { return }
            closing = Closing(items: [.init(vault: vault, task: task)])
        }
        .onChange(of: library.selection) { _, id in
            // Opening a closed Task, from the Archive, ⌘K or search, takes it back among the open ones.
            guard let id, let vault = library.vault(of: id), let task = vault.records[id], task.body.archived == true else { return }
            Tree.reopen(task, in: vault)
            library.reveal(id, in: vault)
        }
        .onReceive(NotificationCenter.default.publisher(for: .newTask)) { _ in
            // Beside the chosen Task, in its folder, or at the top of the first Vault.
            let chosen = library.selection.flatMap { id in library.vault(of: id).map { ($0, $0.records[id]) } }
            guard let vault = chosen?.0 ?? library.vaults.first else { return adding = true }
            let record = chosen?.1
            naming = .init(goal: .task, vault: vault, parent: record?.kind == .folder ? record?.id : record?.body.parent)
        }
    }

    /// Fires just before anything that can reorder the sidebar.
    private var changes: some Publisher<Void, Never> {
        Publishers.MergeMany([library.objectWillChange, table.reordering] + library.vaults.map(\.objectWillChange))
    }

    /// The open Task, or in Select mode a click that picks a Task or puts it back, and a
    /// Shift-click that picks every Task shown from the last click on. Either click with Shift or
    /// Command starts Select mode from the open Task.
    private var selection: Binding<String?> {
        Binding {
            picked == nil ? library.selection : nil
        } set: { id in
            let keys = NSEvent.modifierFlags
            if picked == nil, let id, let open = library.selection, open != id, pickable(id), pickable(open),
               !keys.isDisjoint(with: [.shift, .command]) {
                (picked, anchor) = ([open], open)
            }
            guard var set = picked else { return library.selection = id }
            guard let id, pickable(id) else { return }
            if keys.contains(.shift), let anchor { set.formUnion(span(from: anchor, to: id)) } else { set.formSymmetricDifference([id]) }
            (picked, anchor) = (set, id)
        }
    }

    /// The pickable Tasks the sidebar shows from one to the other, both included.
    private func span(from start: String, to end: String) -> [String] {
        let ranks = order.isEmpty ? library.order() : order
        guard let one = ranks[start], let other = ranks[end] else { return [end] }
        let range = min(one, other)...max(one, other)
        return ranks.filter { range.contains($0.value) && pickable($0.key) && shown($0.key) }.map(\.key)
    }

    /// Whether no folded Vault or folder hides the Task.
    private func shown(_ id: String) -> Bool {
        guard let vault = library.vault(of: id) else { return false }
        var parent = vault.records[id]?.body.parent
        var keys = ["open." + vault.name]
        while let folder = parent {
            keys.append("open." + folder)
            parent = vault.records[folder]?.body.parent
        }
        return keys.allSatisfy { UserDefaults.standard.object(forKey: $0) as? Bool ?? true }
    }

    private func pickable(_ id: String) -> Bool {
        guard let task = library.vault(of: id)?.records[id] else { return false }
        return task.kind == .task && task.body.archived != true && !task.scratchpad
    }

    private func closePicked() {
        let items = (picked ?? []).compactMap { id in
            library.vault(of: id).flatMap { vault in vault.records[id].map { CloseTaskSheet.Item(vault: vault, task: $0) } }
        }
        if !items.isEmpty { closing = Closing(items: items) }
    }

    /// Leaves Select mode once every picked Task is closed.
    private func keepOpenPicks() {
        guard let set = picked else { return }
        let open = set.filter(pickable)
        picked = open.isEmpty ? nil : open
    }

    /// Folds or unfolds every Vault and folder.
    private func fold(_ open: Bool) {
        withAnimation(.easeOut(duration: 0.15)) {
            for vault in library.vaults {
                UserDefaults.standard.set(open, forKey: "open." + vault.name)
                for folder in vault.all(.folder) { UserDefaults.standard.set(open, forKey: "open." + folder.id) }
            }
        }
    }
}

/// Keeps the open Task in view of the List's table, which only the user's own scrolling may take it
/// out of. SwiftUI's visibility callbacks miss rows in a List on the Mac, so this asks the table.
@MainActor
private final class SidebarTable {
    weak var probe: NSView?
    let reordering = ObservableObjectPublisher()
    private var pinned = true
    private var live = false
    private var quietUntil = Date.distantPast
    private var watching: [Any] = []

    private var view: NSTableView? {
        guard let probe else { return nil }
        return sequence(first: probe, next: \.superview).lazy.compactMap(Self.table).first
    }

    func open() {
        pinned = true
        settle()
    }

    func settle() {
        for delay in [0, 50, 300, 1000] {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay)) { self.check() }
        }
    }

    func scrolledByUser(for seconds: Double = 0.3) {
        quietUntil = max(quietUntil, .now + seconds)
        DispatchQueue.main.async { self.check() }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds - 0.05) { self.check() }
    }

    private func check() {
        guard let view, view.selectedRow >= 0, let insets = view.enclosingScrollView?.contentInsets else { return }
        let row = view.rect(ofRow: view.selectedRow)
        var clear = view.visibleRect
        clear.origin.y += insets.top
        clear.size.height -= insets.top + insets.bottom
        let shown = clear.contains(CGPoint(x: clear.midX, y: row.midY))
        if shown || live || Date.now < quietUntil || NSEvent.pressedMouseButtons != 0 {
            pinned = shown
        } else if pinned {
            view.scrollToVisible(CGRect(x: row.minX, y: row.minY - insets.top, width: row.width, height: row.height + insets.top + insets.bottom))
        }
    }

    func attach() {
        guard watching.isEmpty else { return }
        guard let view, let scroll = view.enclosingScrollView else {
            return DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.attach() }
        }
        let center = NotificationCenter.default
        scroll.contentView.postsBoundsChangedNotifications = true
        view.postsFrameChangedNotifications = true
        watching = [
            center.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) { _ in
                MainActor.assumeIsolated { self.check() }
            },
            center.addObserver(forName: NSView.frameDidChangeNotification, object: view, queue: .main) { _ in
                MainActor.assumeIsolated { self.check() }
            },
            center.addObserver(forName: NSScrollView.willStartLiveScrollNotification, object: scroll, queue: .main) { _ in
                MainActor.assumeIsolated { self.live = true }
            },
            center.addObserver(forName: NSScrollView.didEndLiveScrollNotification, object: scroll, queue: .main) { _ in
                MainActor.assumeIsolated {
                    self.live = false
                    self.scrolledByUser()
                }
            },
            NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .keyDown]) { [weak scroll] event in
                MainActor.assumeIsolated {
                    guard let scroll, let window = scroll.window, event.window === window else { return }
                    let over = scroll.bounds.contains(scroll.convert(event.locationInWindow, from: nil))
                    if event.type == .scrollWheel ? over : window.firstResponder === scroll.documentView { self.scrolledByUser() }
                }
                return event
            } as Any,
        ]
    }

    private static func table(in view: NSView) -> NSTableView? {
        view as? NSTableView ?? view.subviews.lazy.compactMap(table).first
    }
}

private struct TableFinder: NSViewRepresentable {
    let table: SidebarTable

    final class Probe: NSView {
        var moved: () -> Void = {}
        override func viewDidMoveToWindow() { if window != nil { moved() } }
    }

    func makeNSView(context: Context) -> NSView {
        let view = Probe()
        table.probe = view
        view.moved = { [table] in table.attach() }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

private struct VaultSection: View {
    @EnvironmentObject private var library: Library
    @ObservedObject var vault: Vault
    @Binding var naming: Sidebar.Naming?
    @Binding var configuring: Vault?
    @Binding var moving: Vault?
    @AppStorage private var open: Bool

    init(vault: Vault, naming: Binding<Sidebar.Naming?>, configuring: Binding<Vault?>, moving: Binding<Vault?>) {
        self.vault = vault
        _naming = naming
        _configuring = configuring
        _moving = moving
        _open = AppStorage(wrappedValue: true, "open." + vault.name)
    }

    var body: some View {
        // The sidebar's own fold shows its chevron only on hover; this one always shows.
        Section {
            if open {
                if let scratchpad = vault.records[vault.scratchpad] {
                    TaskRow(vault: vault, task: scratchpad, naming: $naming).tag(scratchpad.id)
                }
                Children(vault: vault, parent: nil, naming: $naming)
                ArchiveGroup(vault: vault, naming: $naming)
                if let alias = vault.place.alias {
                    UnfiledGroup(items: library.unfiled[alias] ?? [])
                }
            }
        } header: {
            HStack {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { open.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .rotationEffect(.degrees(open ? 90 : 0))
                        Text(vault.name)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Circle().fill(vault.problem != nil ? .orange : vault.online ? .green : .secondary).frame(width: 6, height: 6)
                    .help(vault.problem ?? (vault.online ? "Up to date with \(vault.machine.title)" : "Offline"))
                if vault.pending > 0 { Text("\(vault.pending)").font(.caption2).foregroundStyle(.secondary) }
                Spacer()
                Menu {
                    Button("New Task") { naming = .init(goal: .task, vault: vault, parent: nil) }
                    Button("New Folder") { naming = .init(goal: .folder, vault: vault, parent: nil) }
                    Divider()
                    Button("Vault Settings…") { configuring = vault }
                    if vault.place.alias != nil { Button("Move to Host…") { moving = vault } }
                } label: { Image(systemName: "plus") }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("New Task or Folder in \(vault.name)")
            }
            .dropDestination(for: String.self) { ids, _ in move(ids, into: nil) }
        }
    }

    private func move(_ ids: [String], into parent: String?) -> Bool {
        Tree.move(ids, into: parent, in: vault)
    }
}

/// The folders and Tasks directly inside `parent`, the most recently changed first. While the
/// pointer is over the sidebar they keep their places, and new ones come first.
private struct Children: View {
    @EnvironmentObject private var library: Library
    @ObservedObject var vault: Vault
    let parent: String?
    @Binding var naming: Sidebar.Naming?
    @Environment(\.taskOrder) private var order

    var body: some View {
        ForEach(library.children(of: parent, in: vault, order: order)) { record in
            if record.kind == .folder {
                FolderRow(vault: vault, folder: record, naming: $naming).id(record.id)
            } else {
                TaskRow(vault: vault, task: record, naming: $naming).tag(record.id).id(record.id)
            }
        }

    }
}

private struct FolderRow: View {
    @ObservedObject var vault: Vault
    let folder: Record
    @Binding var naming: Sidebar.Naming?
    @AppStorage private var open: Bool
    @Environment(\.revealed) private var revealed

    init(vault: Vault, folder: Record, naming: Binding<Sidebar.Naming?>) {
        self.vault = vault
        self.folder = folder
        _naming = naming
        _open = AppStorage(wrappedValue: true, "open." + folder.id)
    }

    var body: some View {
        DisclosureGroup(isExpanded: $open) {
            Children(vault: vault, parent: folder.id, naming: $naming)
        } label: {
            Label(folder.body.title ?? "Folder", systemImage: "folder")
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(revealed == folder.id ? Color.accentColor.opacity(0.3) : .clear, in: .rect(cornerRadius: Metric.tiny))
                // A folder only holds Tasks; work happens in a Task.
                .selectionDisabled()
                .draggable(folder.id)
                .dropDestination(for: String.self) { ids, _ in Tree.move(ids, into: folder.id, in: vault) }
                .contextMenu {
                    Button("New Task") { naming = .init(goal: .task, vault: vault, parent: folder.id) }
                    Button("New Folder") { naming = .init(goal: .folder, vault: vault, parent: folder.id) }
                    Button("Rename") { naming = .init(goal: .rename(folder), vault: vault, parent: nil) }
                    Divider()
                    Button("Delete Folder", role: .destructive) { Tree.deleteFolder(folder, in: vault) }
                        .disabled(!Tree.canDelete(folder, in: vault))
                        .help("Only an empty folder can be deleted, archived Tasks included")
                }
        }
    }
}

private struct TaskRow: View {
    @EnvironmentObject private var library: Library
    @ObservedObject var vault: Vault
    let task: Record
    @Binding var naming: Sidebar.Naming?
    @Environment(\.closeTask) private var closeTask
    @Environment(\.picked) private var picked

    var body: some View {
        HStack(spacing: Metric.gap) {
            if let picked, !task.scratchpad, task.body.archived != true {
                Image(systemName: picked.contains(task.id) ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(picked.contains(task.id) ? Color.accentColor : .secondary)
            }
            if task.scratchpad { Image(systemName: "square.and.pencil").foregroundStyle(.secondary) }
            Text(task.body.title ?? "Untitled").lineLimit(2)
            Spacer(minLength: 0)
            MarksView(marks: library.marks(ofTask: task.id))
        }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
            .draggable(task.id)
            .dropDestination(for: String.self) { ids, _ in
                ids.map { library.receive($0, into: task.id) }.contains(true)
            }
            .contextMenu { if !task.scratchpad { menu } }
    }

    @ViewBuilder private var menu: some View {
        Button("Rename") { naming = .init(goal: .rename(task), vault: vault, parent: nil) }
        if let branch = task.body.branch { Button("Copy Branch Name") { Pasteboard.copy(branch) } }
        if let path = task.body.path {
            Button("Copy Worktree Path") { Pasteboard.copy(path) }
            if task.body.machine == nil {
                Button("Show Worktree in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: path)]) }
            }
        }
        Divider()
        if task.body.archived == true {
            Button("Reopen") { Tree.reopen(task, in: vault) }
        } else {
            Button("Close Task…") { closeTask(vault, task) }
        }
    }
}

struct NameSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: Library
    let naming: Sidebar.Naming
    @State private var name = ""

    var body: some View {
        Form {
            TextField(naming.title, text: $name, prompt: Text(prompt))
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .multilineTextAlignment(.leading)
                .onSubmit(save)
        }
        .padding()
        .frame(width: 380)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) { Button("Save", action: save).disabled(trimmed.isEmpty) }
        }
        .onAppear { if case .rename(let record) = naming.goal { name = record.body.title ?? "" } }
    }

    private var prompt: String {
        switch naming.goal {
        case .folder: "Folder name"
        case .rename(let record) where record.kind != .task: "Name"
        default: "What is this Task about, in plain words?"
        }
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func save() {
        guard !trimmed.isEmpty else { return }
        let vault = naming.vault
        switch naming.goal {
        case .task:
            library.newTask(trimmed, in: vault, parent: naming.parent)
        case .folder:
            _ = vault.create(.folder, .init(title: trimmed, parent: naming.parent, position: Tree.next(in: naming.parent, of: vault)))
        case .rename(let record):
            var record = vault.records[record.id] ?? record
            record.body.title = trimmed
            vault.write(record)
        }
        dismiss()
    }
}

private struct AddVault: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: Library
    @State private var name = ""
    @State private var alias = ""

    var body: some View {
        Form {
            TextField("Name", text: $name, prompt: Text("hobby"))
            TextField("Host", text: $alias, prompt: Text("ssh alias, empty for this Mac"))
            Text(taken ? "There is a Vault named \(Names.slug(name)) already." : "The Vault lives on that Host under ~/.sesh/vaults, and this Mac keeps a copy.")
                .font(.caption).foregroundStyle(taken ? .red : .secondary)
        }
        .padding()
        .frame(width: 380)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Add") {
                    let host = alias.trimmingCharacters(in: .whitespaces)
                    library.add(.init(name: Names.slug(name), alias: host.isEmpty ? nil : host))
                    dismiss()
                }
                .disabled(Names.slug(name).isEmpty || taken)
            }
        }
    }

    private var taken: Bool { library.vaults.contains { $0.name == Names.slug(name) } }
}

/// The Agent sessions on the Mac that no Task has adopted, under every Vault.
private struct UnfiledSection: View {
    let title: String
    let items: [Library.Unfiled]

    var body: some View {
        if !items.isEmpty {
            Section(title) { UnfiledGroup(items: items) }
        }
    }
}

private struct UnfiledGroup: View {
    let items: [Library.Unfiled]
    @State private var open = false

    var body: some View {
        if !items.isEmpty {
            DisclosureGroup(isExpanded: $open) {
                ForEach(items) { UnfiledRow(item: $0) }
            } label: {
                Label("Unfiled (\(items.count))", systemImage: "tray").foregroundStyle(.secondary)
                    // A group only folds; it is nothing to open.
                    .selectionDisabled()
            }
        }
    }
}

private struct UnfiledRow: View {
    @EnvironmentObject private var library: Library
    let item: Library.Unfiled
    @State private var stopping = false

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(item.name).lineLimit(1)
            Text("\(item.agent.title) in \(item.cwd)").font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
        }
        .draggable(Library.unfiledPrefix + item.id)
        .help("Drag onto a Task to adopt it")
        .contextMenu { UnfiledMenuItems(item: item, stopping: $stopping) }
        .confirmsStopping(item, isPresented: $stopping, library: library)
    }
}

/// Closed Tasks, out of the way but still readable and searchable.
private struct ArchiveGroup: View {
    @ObservedObject var vault: Vault
    @Binding var naming: Sidebar.Naming?
    @State private var open = false

    var body: some View {
        let archived = Tree.archived(in: vault)
        if !archived.isEmpty {
            DisclosureGroup(isExpanded: $open) {
                ForEach(archived) { TaskRow(vault: vault, task: $0, naming: $naming).tag($0.id) }
            } label: {
                Label("Archive (\(archived.count))", systemImage: "archivebox").foregroundStyle(.secondary)
                    .selectionDisabled()
            }
        }
    }
}

extension Library {
    static let unfiledPrefix = "unfiled:"

    /// Something dropped on a Task: an Unfiled Agent session, or an Agent session or Document
    /// of another Task. Whether it was taken.
    func receive(_ dropped: String, into task: String) -> Bool {
        guard dropped.hasPrefix(Self.unfiledPrefix) else { return move(dropped, to: task) }
        let id = String(dropped.dropFirst(Self.unfiledPrefix.count))
        guard let item = unfiled.values.joined().first(where: { $0.id == id }) else { return false }
        adopt(item, into: task)
        return true
    }
}

extension EnvironmentValues {
    /// Asks the sidebar to confirm closing a Task. The sheet hangs off the sidebar, not the row,
    /// because closing moves the row to the Archive while the sheet is still going away.
    @Entry var closeTask: (Vault, Record) -> Void = { _, _ in }
    /// The Tasks picked in the sidebar's Select mode, nil outside it.
    @Entry var picked: Set<String>? = nil
    @Entry var revealed: String? = nil
}
