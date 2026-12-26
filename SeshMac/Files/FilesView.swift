import QuickLook
import SwiftUI

/// A Files Tab: two Sides, each a folder on a Machine, worked from the keyboard as in Marta,
/// with Total Commander's F-keys as well.
struct FilesView: View {
    @EnvironmentObject private var library: Library
    @ObservedObject var model: FilesModel
    @ObservedObject private var phones = Phones.shared
    let task: String
    @AppStorage("filesHidden") private var hidden = false
    /// The Side whose list has the keys, if either does.
    @State private var focused: Int?
    @State private var asking: Asking?
    @State private var deleting: [String] = []

    /// What a sheet asks for: a new name, a folder, or a path to go to.
    struct Asking: Identifiable {
        enum Goal { case rename(String), folder, file, path }
        let goal: Goal
        let side: Int
        var text: String
        var id: String { "\(side)\(text)" }
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(model.sides.indices, id: \.self) { index in
                if index > 0 { Divider() }
                SideView(model: model, side: model.sides[index], hidden: hidden, active: model.focus == index, machines: machines,
                         focused: $focused, index: index, act: { act($0, on: index) },
                         drop: { plan, machine, folder in
                             transfer(plan.paths, from: FileSideModel(FileSide(machine: machine, path: FilePaths.parent(plan.paths[0]))),
                                      to: model.sides[index], into: folder, move: plan.move)
                         })
            }
        }
        .task {
            await model.load()
            focused = model.focus
            #if DEBUG
            // `-filesSelect NAME -filesAction copy` picks NAME on the left Side and acts, for tests with no keys.
            if let name = UserDefaults.standard.string(forKey: "filesSelect"),
               let action = UserDefaults.standard.string(forKey: "filesAction").flatMap(Action.init) {
                model.sides[0].selection = [name]
                act(action, on: 0)
            }
            #endif
        }
        .onChange(of: focused) { _, now in if let now { model.focus = now } }
        .background { shortcuts }
        .sheet(item: $asking) { asked in
            AskSheet(asking: asked) { answer($0, to: asked) }
        }
        .confirmationDialog(deleteQuestion, isPresented: Binding(get: { !deleting.isEmpty }, set: { if !$0 { deleting = [] } })) {
            Button(trashes ? "Move to Trash" : "Delete", role: .destructive) { remove(deleting, on: model.current, confirmed: true) }
        } message: {
            Text(trashes ? "You can put it back from the Trash." : "\(model.current.title) has no Trash, so this cannot be undone.")
        }
    }

    private var machines: [String?] {
        let hosts = library.machines.compactMap(\.alias).sorted()
        return [nil] + hosts + phones.all.map { "phone:" + $0.udid }
    }

    private var trashes: Bool { model.current.machine == nil }

    private var deleteQuestion: String {
        let verb = trashes ? "Move to Trash" : "Delete"
        return deleting.count == 1 ? "\(verb) “\(FilePaths.name(deleting[0]))”?" : "\(verb) \(deleting.count) items?"
    }

    /// The ⌘ keys, active only while a Side's list has the focus, so the path field keeps its own.
    private var shortcuts: some View {
        Group {
            key("t") { act(.newTab, on: model.focus) }
            // With one Folder tab left, ⌘W falls through to the menu and closes the Files Tab.
            key("w") { model.closeTab(model.shown[model.focus], on: model.focus) }.disabled(model.tabs[model.focus].count < 2)
            key(.tab, .control) { model.cycleTab(by: 1, on: model.focus) }
            key(.tab, [.control, .shift]) { model.cycleTab(by: -1, on: model.focus) }
            key("c") { act(.copyClip, on: model.focus) }
            key("v") { act(.paste, on: model.focus) }
            key("v", [.command, .option]) { act(.pasteMove, on: model.focus) }
            key("r") { act(.rename, on: model.focus) }
            key("n", [.command, .shift]) { act(.newFolder, on: model.focus) }
            key("l") { act(.goTo, on: model.focus) }
            key("=") { act(.follow, on: model.focus) }
            key(".", [.command, .shift]) { hidden.toggle() }
            key(.upArrow) { act(.up, on: model.focus) }
            key(.delete) { act(.delete, on: model.focus) }
            key(.return) { act(.keep, on: model.focus) }
        }
        .hidden()
    }

    private func key(_ key: KeyEquivalent, _ modifiers: EventModifiers = .command, action: @escaping () -> Void) -> some View {
        Button("", action: action).keyboardShortcut(key, modifiers: modifiers).disabled(focused == nil)
    }

    enum Action: String {
        case open, keep, up, copy, move, copyClip, paste, pasteMove, rename, newFolder, newFile, delete, goTo, follow, mark, download, refresh
        case newTab, openInTab, showInFinder
    }

    private func act(_ action: Action, on index: Int) {
        let side = model.sides[index]
        let other = model.sides[1 - index]
        let picked = side.picked
        switch action {
        case .open:
            guard let name = side.selection.first, side.selection.count == 1, let entry = side.entry(name) else { return }
            if entry.folder { Task { await side.go(side.path(of: name)) } } else { preview(side.path(of: name), on: side, keep: false) }
        case .keep:
            guard side.selection.count == 1, let name = side.selection.first, side.entry(name)?.folder == false else { return }
            preview(side.path(of: name), on: side, keep: true)
        case .up: Task { await side.up() }
        case .copy, .move:
            guard !picked.isEmpty else { return }
            transfer(picked, from: side, to: other, move: action == .move)
        case .copyClip:
            guard !picked.isEmpty else { return }
            FilesClipboard.put(picked, on: side.machine)
        case .paste, .pasteMove:
            guard let held = FilesClipboard.take() else { return }
            let source = FileSideModel(FileSide(machine: held.machine, path: FilePaths.parent(held.paths[0])))
            transfer(held.paths, from: source, to: side, move: action == .pasteMove)
        case .rename:
            guard side.selection.count == 1, let name = side.selection.first, side.files.writable(side.folder) else { return }
            asking = Asking(goal: .rename(name), side: index, text: name)
        case .newFolder: asking = Asking(goal: .folder, side: index, text: "")
        case .newFile: asking = Asking(goal: .file, side: index, text: "")
        case .delete:
            guard side.typed.isEmpty else { return side.typed = "" }
            remove(picked, on: side, confirmed: false)
        case .goTo: asking = Asking(goal: .path, side: index, text: side.folder)
        case .follow:
            Task {
                if other.machine != side.machine { await other.show(side.machine) }
                await other.go(side.folder)
            }
        case .mark: break
        case .download:
            for path in picked { Transfers.shared.download(path, from: side.files, named: side.title) }
        case .refresh: Task { await side.refresh() }
        case .newTab: model.openTab(side.folder, on: index)
        case .openInTab: for path in picked where path.hasSuffix("/") { model.openTab(path, on: index) }
        case .showInFinder:
            guard side.machine == nil else { return }
            NSWorkspace.shared.activateFileViewerSelecting((picked.isEmpty ? [side.folder] : picked).map { URL(filePath: $0) })
        }
    }

    private func transfer(_ paths: [String], from source: FileSideModel, to target: FileSideModel, into folder: String? = nil, move: Bool) {
        let folder = folder ?? target.folder
        guard target.files.writable(folder), !move || source.files.writable(source.folder) else { return }
        Transfers.shared.start(paths, from: source.files, named: source.title, into: folder, on: target.files,
                               named: target.title, move: move) {
            Task { for side in model.sides { await side.refresh() } }
        }
    }

    private func remove(_ paths: [String], on side: FileSideModel, confirmed: Bool) {
        guard !paths.isEmpty, side.files.writable(side.folder) else { return }
        guard confirmed else { return deleting = paths }
        deleting = []
        Task {
            do { try await side.files.delete(paths) } catch { side.fail(error) }
            await side.refresh()
        }
    }

    private func answer(_ text: String, to asked: Asking) {
        let side = model.sides[asked.side]
        let name = text.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        Task {
            do {
                switch asked.goal {
                case .rename(let old):
                    guard name != old, !name.contains("/") else { return }
                    try await side.files.move(side.path(of: old), to: FilePaths.join(side.folder, name))
                    await side.go(side.folder, select: name)
                case .folder:
                    try await side.files.makeFolder(FilePaths.join(side.folder, name))
                    await side.go(side.folder, select: name)
                case .file:
                    let path = FilePaths.join(side.folder, name)
                    let empty = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
                    FileManager.default.createFile(atPath: empty.path, contents: nil)
                    defer { try? FileManager.default.removeItem(at: empty) }
                    try await side.files.write(empty, to: path) { _ in }
                    await side.go(side.folder, select: name)
                    preview(path, on: side, keep: true)
                case .path:
                    let home = name.hasPrefix("~") && side.machine == nil ? NSHomeDirectory() + name.dropFirst() : name
                    await side.go(home.hasSuffix("/") ? home : home + "/")
                }
            } catch {
                side.fail(error)
            }
        }
    }

    /// Opens a file in the Tab's Preview, or straight as a kept Document.
    private func preview(_ path: String, on side: FileSideModel, keep: Bool) {
        let document: DocumentText
        if let machine = FileMachines.machine(side.machine) {
            document = DocumentText(vault: model.vault, path: path, machine: machine)
        } else {
            let files = side.files
            document = DocumentText(vault: model.vault, path: path, machine: .mac, source: .init(
                read: { try await FilesSource.read(path, from: files) },
                write: { try await FilesSource.write($0, to: path, on: files) }, files: files))
        }
        library.preview(document, from: model.id, in: task)
        if keep { library.keepPreview(of: model.id, in: task) }
    }
}

/// Reads and writes whole small files through a FileSystem, for a Preview of a file on an iPhone.
enum FilesSource {
    @MainActor
    static func read(_ path: String, from files: FileSystem) async throws -> Data {
        let local = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: local) }
        try await files.read(path, into: local) { _ in }
        return try Data(contentsOf: local)
    }

    @MainActor
    static func write(_ data: Data, to path: String, on files: FileSystem) async throws {
        let local = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: local) }
        try data.write(to: local)
        try await files.write(local, to: path) { _ in }
    }
}

/// The files ⌘C picked, for ⌘V on a Side to copy; their paths go on the pasteboard as text too.
@MainActor
enum FilesClipboard {
    private static var held: (machine: String?, paths: [String], count: Int)?

    static func put(_ paths: [String], on machine: String?) {
        let board = NSPasteboard.general
        board.clearContents()
        if machine == nil { board.writeObjects(paths.map { URL(filePath: FilePaths.bare($0)) as NSURL }) }
        board.setString(paths.joined(separator: "\n"), forType: .string)
        held = (machine, paths, board.changeCount)
    }

    /// What was copied in a Side, or files copied in Finder, as long as nothing was copied since.
    static func take() -> (machine: String?, paths: [String])? {
        let board = NSPasteboard.general
        if let held, held.count == board.changeCount { return (held.machine, held.paths) }
        return FileDrag(board).map { ($0.machine, $0.paths) }
    }
}

private struct SideView: View {
    @Environment(\.flavour) private var flavour
    @ObservedObject var model: FilesModel
    @ObservedObject var side: FileSideModel
    let hidden: Bool
    let active: Bool
    let machines: [String?]
    @Binding var focused: Int?
    let index: Int
    let act: (FilesView.Action) -> Void
    let drop: (_ plan: FileDrop, _ machine: String?, _ folder: String) -> Void
    /// The file Quick Look shows, while its panel is open.
    @State private var looking: URL?

    var body: some View {
        let rows = side.shown(hidden: hidden)
        VStack(spacing: 0) {
            header
            if model.tabs[index].count > 1 { folderTabs }
            Divider()
            list(rows)
            footer
        }
        .background(flavour(.base))
        .onReceive(Phones.shared.$all) { phones in
            guard let udid = side.machine.flatMap(FileMachines.phone), side.problem != nil, phones.contains(where: { $0.udid == udid }) else { return }
            Task { await side.refresh() }
        }
    }

    private func list(_ rows: [FileEntry]) -> some View {
        FilesTable(side: side, rows: rows, focused: focused == index,
                   focus: { now in if now { focused = index } else if focused == index { focused = nil } },
                   key: { key($0, rows: rows) }, menu: menu, open: { act($0 && side.picked.first?.hasSuffix("/") == true ? .openInTab : .open) }, drop: drop)
        .quickLookPreview($looking)
        .onChange(of: side.selection) { if looking != nil { Task { await lookAt(rows) } } }
        .task(id: side.typed) {
            guard !side.typed.isEmpty, (try? await Task.sleep(for: .seconds(1.5))) != nil else { return }
            side.typed = ""
        }
    }

    /// What a right click offers for the picked rows, or for the folder when it hit none.
    private func menu() -> NSMenu {
        let menu = ActionMenu()
        let picked = side.picked
        guard !picked.isEmpty else {
            menu.add("New Folder…") { act(.newFolder) }
            menu.add("New File…") { act(.newFile) }
            menu.add("New Tab") { act(.newTab) }
            menu.divide()
            if side.machine == nil { menu.add("Show in Finder") { act(.showInFinder) } }
            menu.add("Refresh") { act(.refresh) }
            return menu
        }
        if picked.count == 1 { menu.add("Open") { act(.open) } }
        if picked.contains(where: { $0.hasSuffix("/") }) { menu.add("Open in New Tab") { act(.openInTab) } }
        if side.machine == nil { menu.add("Show in Finder") { act(.showInFinder) } }
        menu.divide()
        menu.add("Copy to Other Side") { act(.copy) }
        menu.add("Move to Other Side") { act(.move) }
        menu.add("Download") { act(.download) }
        menu.divide()
        if picked.count == 1 { menu.add("Rename…") { act(.rename) } }
        menu.add("Copy Path") { Pasteboard.copy(picked.joined(separator: "\n")) }
        menu.divide()
        menu.add("Delete") { act(.delete) }
        return menu
    }

    private var folderTabs: some View {
        HStack(spacing: Metric.tiny) {
            ForEach(Array(model.tabs[index].enumerated()), id: \.element.id) { position, tab in
                FolderTab(tab: tab, selected: tab === side) {
                    model.showTab(position, on: index)
                    focused = index
                } close: {
                    model.closeTab(position, on: index)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Metric.gap)
        .padding(.vertical, Metric.tiny)
        .background(flavour(.mantle))
    }

    private var header: some View {
        HStack(spacing: Metric.gap) {
            Menu {
                ForEach(machines, id: \.self) { machine in
                    Button { Task { await side.show(machine) } } label: {
                        Label(FileMachines.title(machine), systemImage: FileMachines.icon(machine))
                    }
                }
            } label: {
                Label(side.title, systemImage: FileMachines.icon(side.machine))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            Text(side.folder).font(.ui(Metric.small)).foregroundStyle(flavour(.subtext0))
                .lineLimit(1).truncationMode(.head)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onTapGesture(count: 2) { act(.goTo) }
                .help(side.folder)
                .contextMenu {
                    Button("Copy Path") { Pasteboard.copy(side.folder) }
                    if side.machine == nil {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: side.folder)]) }
                    }
                    Button("Go to Folder…") { act(.goTo) }
                }
            if side.loading { ProgressView().controlSize(.small) }
            Button("New Tab", systemImage: "plus") {
                act(.newTab)
                focused = index
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless).help("New Tab (⌘T)")
        }
        .padding(.horizontal, Metric.pad)
        .padding(.vertical, Metric.gap)
        .background(active ? flavour(.surface0) : flavour(.mantle))
    }

    private var footer: some View {
        HStack {
            if let problem = side.problem {
                Text(problem).foregroundStyle(flavour(.red)).lineLimit(2)
            } else if !side.typed.isEmpty {
                Label(side.typed, systemImage: "magnifyingglass")
                    .foregroundStyle(match(side.shown(hidden: hidden)) == nil ? flavour(.red) : flavour(.text))
            } else {
                Text(summary).foregroundStyle(flavour(.subtext0))
            }
            Spacer()
        }
        .font(.ui(Metric.small))
        .padding(.horizontal, Metric.pad)
        .padding(.vertical, Metric.tiny)
    }

    private var summary: String {
        let shown = side.shown(hidden: hidden)
        let picked = shown.filter { side.selection.contains($0.name) }
        guard picked.count > 1 else { return "\(shown.count) items" }
        let bytes = picked.compactMap { $0.folder ? nil : $0.size }.reduce(0, +)
        return "\(picked.count) of \(shown.count) selected, \(bytes.formatted(.byteCount(style: .file)))"
    }

    /// Keys without ⌘, which reach the focused list itself.
    private func key(_ event: NSEvent, rows: [FileEntry]) -> Bool {
        let held = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let plain = held.isEmpty
        switch event.specialKey {
        case .tab? where plain, .backTab? where held == .shift: focused = 1 - index
        case .carriageReturn? where plain, .enter? where plain: act(.open)
        case .delete? where plain: back(rows)
        case .f3?: act(.open)
        case .f4?: act(.keep)
        case .f5?: act(.copy)
        case .f6?: act(held == .shift ? .rename : .move)
        case .f7?: act(.newFolder)
        case .f8?: act(.delete)
        case .insert?: mark(rows)
        default: return character(event, held: held, rows: rows)
        }
        return true
    }

    private func character(_ event: NSEvent, held: NSEvent.ModifierFlags, rows: [FileEntry]) -> Bool {
        guard held.isEmpty || held == .shift, let character = event.characters?.first else { return false }
        switch character {
        case "\u{1B}" where !(side.typed.isEmpty && side.selection.isEmpty):
            side.typed = ""
            side.selection = []
        case " " where held.isEmpty:
            if looking == nil { Task { await lookAt(rows) } } else { looking = nil }
        case _ where character.isLetter || character.isNumber || character.isPunctuation:
            side.typed += String(character)
            jump(rows)
        default: return false
        }
        return true
    }

    /// Adds the row under the cursor to the selection and moves on, as Total Commander's Insert does.
    private func mark(_ rows: [FileEntry]) {
        let indices = rows.indices.filter { side.selection.contains(rows[$0].name) }
        guard let last = indices.max() else { if let first = rows.first { side.selection = [first.name] }; return }
        if last + 1 < rows.count {
            side.reveal = rows[last + 1].name
            side.selection.insert(rows[last + 1].name)
        }
    }

    /// Shows the selected file in the system's Quick Look panel, copying it here first from
    /// another Machine; one too large to copy unasked opens in the Preview, which asks.
    private func lookAt(_ rows: [FileEntry]) async {
        guard let entry = rows.first(where: { side.selection.contains($0.name) }) else { return }
        let path = side.path(of: entry.name)
        if side.files === MacFiles.shared { return looking = URL(filePath: FilePaths.bare(path)) }
        guard !entry.folder, entry.size ?? 0 <= DocumentText.askAbove else { return act(.open) }
        do {
            looking = try await PreviewCache.copy(of: path, on: side.machine ?? "", from: side.files, entry: entry)
        } catch {
            side.fail(error)
        }
    }

    /// Typing a name moves to the first row that starts with what was typed, until 1.5 seconds pass without a key.
    private func jump(_ rows: [FileEntry]) {
        guard let found = match(rows) else { return }
        side.reveal = found.name
        side.selection = [found.name]
    }

    private func match(_ rows: [FileEntry]) -> FileEntry? {
        let lower = side.typed.lowercased()
        return rows.first { $0.name.lowercased().hasPrefix(lower) }
    }

    /// Backspace takes back a typed character while a search shows, and otherwise goes up a folder.
    private func back(_ rows: [FileEntry]) {
        guard !side.typed.isEmpty else { return act(.up) }
        side.typed.removeLast()
        if !side.typed.isEmpty { jump(rows) }
    }
}

/// One Folder tab in a Side's strip. A drag that rests on it shows its folder, to drop there.
private struct FolderTab: View {
    @ObservedObject var tab: FileSideModel
    let selected: Bool
    let show: () -> Void
    let close: () -> Void
    @State private var targeted = false

    var body: some View {
        HStack(spacing: Metric.tiny) {
            Button(action: show) {
                Label(FilePaths.name(tab.folder), systemImage: FileMachines.icon(tab.machine))
                    .lineLimit(1).truncationMode(.middle).contentShape(.rect)
            }
            .buttonStyle(.plain)
            Button("Close Tab", systemImage: "xmark", action: close)
                .labelStyle(.iconOnly).imageScale(.small).buttonStyle(.borderless).help("Close Tab (⌘W)")
        }
        .font(.ui(Metric.caption))
        .padding(.horizontal, Metric.gap)
        .padding(.vertical, Metric.tiny)
        .background(selected || targeted ? Color.primary.opacity(0.1) : .clear, in: .rect(cornerRadius: 6))
        .help("\(tab.folder) on \(tab.title)")
        .onDrop(of: [.item], isTargeted: $targeted) { _ in false }
        .task(id: targeted) {
            guard targeted, (try? await Task.sleep(for: .seconds(0.7))) != nil else { return }
            show()
        }
    }
}

/// A one-line question: a new name, a new folder's or file's name, or a path to go to.
private struct AskSheet: View {
    @Environment(\.dismiss) private var dismiss
    let asking: FilesView.Asking
    let done: (String) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    private var title: String {
        switch asking.goal {
        case .rename(let name): "Rename “\(name)”"
        case .folder: "New Folder"
        case .file: "New File"
        case .path: "Go to Folder"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metric.pad) {
            Text(title).font(.headline)
            TextField("Name", text: $text).textFieldStyle(.roundedBorder).focused($focused).onSubmit(submit)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("OK", action: submit).keyboardShortcut(.defaultAction)
            }
        }
        .padding(Metric.wide)
        .frame(width: 420)
        .onAppear {
            text = asking.text
            focused = true
        }
    }

    private func submit() {
        done(text)
        dismiss()
    }
}
