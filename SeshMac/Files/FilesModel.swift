import SwiftUI

/// The Machines a Side can look at, by the key a `FileSide` keeps.
@MainActor
enum FileMachines {
    private static var hosts: [String: HostFiles] = [:]

    static func files(_ key: String?) -> FileSystem {
        guard let key else { return MacFiles.shared }
        if let udid = phone(key) { return Phones.shared.files(udid) }
        if let known = hosts[key] { return known }
        let files = HostFiles(Machine.named(key))
        hosts[key] = files
        return files
    }

    static func title(_ key: String?) -> String {
        guard let key else { return Machine.mac.title }
        if let udid = phone(key) { return Phones.shared.name(of: udid) }
        return key
    }

    static func icon(_ key: String?) -> String {
        guard let key else { return "laptopcomputer" }
        return phone(key) == nil ? "server.rack" : "iphone"
    }

    /// The Machine that runs a Side's commands; an iPhone has none.
    static func machine(_ key: String?) -> Machine? { key.flatMap(phone) == nil ? Machine.named(key) : nil }

    static func phone(_ key: String) -> String? { key.hasPrefix("phone:") ? String(key.dropFirst(6)) : nil }
}

/// One Folder tab of a Side: the folder it lists, how, and what is selected in it.
@MainActor
final class FileSideModel: ObservableObject, Identifiable {
    @Published private(set) var machine: String?
    @Published private(set) var folder = ""
    @Published private(set) var entries: [FileEntry] = []
    @Published var selection: Set<String> = []
    @Published var order = [KeyPathComparator(\FileEntry.name, comparator: .localizedStandard)]
    @Published private(set) var problem: String?
    @Published private(set) var loading = false
    /// What was typed to find a row, cleared when typing pauses.
    @Published var typed = ""
    /// The row to scroll to once it is listed.
    var reveal: String?
    /// How far the list was scrolled when last shown, or nil at its top.
    var offset: CGFloat?
    /// Called when the Side looks somewhere else, for its Tab to remember.
    var moved: () -> Void = {}
    /// Every folder either Side listed, by Machine and folder, shown at once on a return while it is listed afresh.
    private static var listed: [String: [FileEntry]] = [:]
    private var visit = 0

    init(_ side: FileSide) {
        machine = side.machine
        folder = side.path
    }

    var place: FileSide { FileSide(machine: machine, path: folder) }
    var files: FileSystem { FileMachines.files(machine) }
    var title: String { FileMachines.title(machine) }

    /// The entries in their order, folders first; hidden ones only when asked for.
    func shown(hidden: Bool) -> [FileEntry] {
        let visible = hidden ? entries : entries.filter { !$0.name.hasPrefix(".") }
        return visible.filter(\.folder).sorted(using: order) + visible.filter { !$0.folder }.sorted(using: order)
    }

    func path(of name: String) -> String { FilePaths.join(folder, name) + (entry(name)?.folder == true ? "/" : "") }
    func entry(_ name: String) -> FileEntry? { entries.first { $0.name == name } }
    var picked: [String] { selection.map(path(of:)) }

    /// Looks at another Machine, starting where it starts.
    func show(_ machine: String?) async {
        self.machine = machine
        folder = ""
        await go(nil)
    }

    /// Lists `path`, or the Machine's start, keeping `select` picked when it is there.
    func go(_ path: String?, select: String? = nil) async {
        visit += 1
        let mine = visit
        loading = true
        defer { if visit == mine { loading = false } }
        do {
            var (start, select) = (path ?? folder, select)
            if start.isEmpty { start = try await files.start() }
            if start != folder, let known = Self.listed[key(start)] {
                let there = known.contains { $0.name == select }
                show(start, known, select: there ? select : nil)
                if there { select = nil }
            }
            let (here, found) = try await files.list(start)
            guard visit == mine else { return }
            Self.listed[key(here)] = found
            show(here, found, select: select)
        } catch {
            guard visit == mine else { return }
            problem = error.localizedDescription
            if folder.isEmpty { folder = path ?? "/" }
        }
    }

    private func key(_ folder: String) -> String { "\(machine ?? "")|\(folder.hasSuffix("/") ? folder : folder + "/")" }

    private func show(_ here: String, _ found: [FileEntry], select: String?) {
        let changed = here != folder
        (folder, entries, problem) = (here, found, nil)
        if changed { (reveal, offset) = (nil, nil) }
        if let select { (selection, reveal) = ([select], select) }
        else if changed { selection = [] } else { selection = selection.filter { entry($0) != nil } }
        if changed { moved() }
    }

    func refresh() async { await go(folder) }

    func fail(_ error: Error) { problem = error.localizedDescription }

    func up() async {
        guard folder != "/", !folder.isEmpty else { return }
        await go(FilePaths.parent(folder), select: FilePaths.name(folder))
    }
}

/// A Files Tab: its two Sides, their Folder tabs and which Side has the focus, kept in its Document record.
@MainActor
final class FilesModel: ObservableObject {
    let id: String
    let vault: Vault
    /// Each Side's Folder tabs, and which of them it shows.
    @Published private(set) var tabs: [[FileSideModel]] = []
    @Published private(set) var shown: [Int] = []
    @Published var focus = 0

    private static var open: [String: FilesModel] = [:]

    static func of(_ id: String, in vault: Vault) -> FilesModel {
        if let known = open[id] { return known }
        let model = FilesModel(id: id, vault: vault)
        open[id] = model
        return model
    }

    private init(id: String, vault: Vault) {
        self.id = id
        self.vault = vault
        let body = vault.records[id]?.body
        let folder = body?.path.map { $0.hasSuffix("/") ? $0 : FilePaths.parent($0) }
        let start = FileSide(machine: body?.machine, path: body?.kind == "files" ? "" : folder ?? "")
        let kept = body?.sides ?? [start, start]
        tabs = kept.prefix(2).map { side in (side.tabs ?? [side]).map(tab) }
        shown = zip(kept, tabs).map { min(max($0.shown ?? 0, 0), $1.count - 1) }
    }

    /// The Folder tab each Side shows.
    var sides: [FileSideModel] { zip(tabs, shown).map { $0[$1] } }

    private func tab(_ place: FileSide) -> FileSideModel {
        let tab = FileSideModel(place)
        tab.moved = { [weak self] in self?.remember() }
        return tab
    }

    /// Opens `folder` in a new Folder tab beside the one the Side shows, on the same Machine.
    func openTab(_ folder: String, on side: Int) {
        let made = tab(FileSide(machine: sides[side].machine, path: ""))
        tabs[side].insert(made, at: shown[side] + 1)
        shown[side] += 1
        Task { await made.go(folder) }
    }

    func showTab(_ position: Int, on side: Int) {
        guard tabs[side].indices.contains(position), position != shown[side] else { return }
        shown[side] = position
        remember()
        let tab = sides[side]
        Task { await tab.go(tab.folder.isEmpty ? nil : tab.folder) }
    }

    func cycleTab(by step: Int, on side: Int) {
        showTab((shown[side] + step + tabs[side].count) % tabs[side].count, on: side)
    }

    /// Closes a Folder tab, unless it is the Side's last.
    func closeTab(_ position: Int, on side: Int) {
        guard tabs[side].count > 1 else { return }
        let next = position < shown[side] || shown[side] == tabs[side].count - 1 ? shown[side] - 1 : shown[side]
        let closing = position == shown[side]
        tabs[side].remove(at: position)
        shown[side] = next
        remember()
        if closing { Task { [tab = sides[side]] in await tab.go(tab.folder.isEmpty ? nil : tab.folder) } }
    }

    var current: FileSideModel { sides[focus] }

    func load() async {
        await withTaskGroup(of: Void.self) { group in
            for side in sides where side.entries.isEmpty { group.addTask { await side.go(side.folder.isEmpty ? nil : side.folder) } }
        }
    }

    /// Shows `path` on `machine` in the Side with the focus, as a folder path opened from a Conversation does.
    func reveal(_ path: String, on machine: String?) async {
        let folder = path.hasSuffix("/") ? path : FilePaths.parent(path)
        if current.machine != machine { await current.show(machine) }
        await current.go(folder, select: path.hasSuffix("/") ? nil : FilePaths.name(path))
    }

    private func remember() {
        guard var record = vault.records[id] else { return }
        let sides = zip(tabs, shown).map { tabs, shown in
            var side = tabs[shown].place
            if tabs.count > 1 { (side.tabs, side.shown) = (tabs.map(\.place), shown) }
            return side
        }
        guard record.body.sides != sides else { return }
        record.body.sides = sides
        vault.write(record)
    }
}

extension FileEntry {
    var bytes: Int64 { folder ? -1 : size ?? -1 }
    var date: Date { modified ?? .distantPast }
}

extension FileEntry: Identifiable {
    var id: String { name }
}
