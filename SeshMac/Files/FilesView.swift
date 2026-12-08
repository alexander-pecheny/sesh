import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// A Files Tab: two Sides, each a folder on a Machine, worked from the keyboard as in Marta,
/// with Total Commander's F-keys as well.
struct FilesView: View {
    @EnvironmentObject private var library: Library
    @ObservedObject var model: FilesModel
    @ObservedObject private var phones = Phones.shared
    let task: String
    @AppStorage("filesHidden") private var hidden = false
    @FocusState private var focused: Int?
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
                SideView(side: model.sides[index], hidden: hidden, active: model.focus == index, machines: machines,
                         focused: $focused, index: index, act: { act($0, on: index) },
                         drop: { drop($0, from: $1, on: index) })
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
            let source = FileSideModel(FileSide(machine: held.machine, path: ""))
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
        }
    }

    private func transfer(_ paths: [String], from source: FileSideModel, to target: FileSideModel, move: Bool) {
        guard target.files.writable(target.folder), !move || source.files.writable(source.folder) else { return }
        Transfers.shared.start(paths, from: source.files, named: source.title, into: target.folder, on: target.files,
                               named: target.title, move: move) {
            Task { for side in model.sides { await side.refresh() } }
        }
    }

    /// Files dropped on a Side go into its folder: moved on the same Machine, and on the Mac on the
    /// same disk, copied otherwise, as Finder does; Option copies and Command moves.
    private func drop(_ paths: [String], from machine: String?, on index: Int) {
        let target = model.sides[index]
        guard !paths.isEmpty, machine != target.machine || paths.contains(where: { FilePaths.parent($0) != target.folder }) else { return }
        let keys = NSEvent.modifierFlags
        let volume = { (path: String) in
            (try? URL(filePath: FilePaths.bare(path)).resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
        }
        let near = machine == target.machine && (machine != nil || volume(paths[0]).map { $0 == volume(target.folder) } == true)
        let move = keys.contains(.command) || near && !keys.contains(.option)
        transfer(paths, from: FileSideModel(FileSide(machine: machine, path: "")), to: target, move: move)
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

/// What a Side drags, so a drop on the other Side needs no copy through the Mac.
@MainActor
enum FilesDrag {
    static var current: (machine: String?, paths: [String])?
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
        let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else { return nil }
        return (nil, urls.map { $0.hasDirectoryPath ? $0.path + "/" : $0.path })
    }
}

private struct SideView: View {
    @Environment(\.flavour) private var flavour
    @ObservedObject var side: FileSideModel
    let hidden: Bool
    let active: Bool
    let machines: [String?]
    var focused: FocusState<Int?>.Binding
    let index: Int
    let act: (FilesView.Action) -> Void
    let drop: (_ paths: [String], _ machine: String?) -> Void
    /// The file Quick Look shows, while its panel is open.
    @State private var looking: URL?
    /// Where Shift and an arrow started selecting, and the row it reached.
    @State private var anchor: String?
    @State private var lead: String?

    var body: some View {
        let rows = side.shown(hidden: hidden)
        VStack(spacing: 0) {
            header
            Divider()
            ScrollViewReader { proxy in list(rows, proxy: proxy) }
            footer
        }
        .background(flavour(.base))
        .onReceive(Phones.shared.$all) { phones in
            guard let udid = side.machine.flatMap(FileMachines.phone), side.problem != nil, phones.contains(where: { $0.udid == udid }) else { return }
            Task { await side.refresh() }
        }
    }

    private func list(_ rows: [FileEntry], proxy: ScrollViewProxy) -> some View {
        Table(of: FileEntry.self, selection: $side.selection, sortOrder: $side.order) {
            TableColumn("Name", value: \.name, comparator: .localizedStandard) { entry in
                Label { Text(entry.name).lineLimit(1).truncationMode(.middle) } icon: {
                    Image(systemName: entry.folder ? "folder.fill" : "doc").foregroundStyle(entry.folder ? flavour(.blue) : flavour(.subtext0))
                }
                .opacity(entry.name.hasPrefix(".") ? 0.6 : 1)
            }
            TableColumn("Size", value: \.bytes) { entry in
                Text(entry.folder ? "—" : entry.size.map { $0.formatted(.byteCount(style: .file)) } ?? "")
                    .monospacedDigit().foregroundStyle(flavour(.subtext0)).frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(80)
            TableColumn("Modified", value: \.date) { entry in
                Text(entry.modified.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "")
                    .monospacedDigit().foregroundStyle(flavour(.subtext0))
            }
            .width(150)
        } rows: {
            ForEach(rows) { entry in TableRow(entry).itemProvider { provider(entry) } }
        }
        .onDrop(of: [.item], isTargeted: nil) { dropped($0) }
        .contextMenu(forSelectionType: String.self) { names in
            if !names.isEmpty {
                Button("Open") { act(.open) }
                Button("Copy to Other Side") { act(.copy) }
                Button("Move to Other Side") { act(.move) }
                Button("Download") { act(.download) }
                Divider()
                if names.count == 1 { Button("Rename…") { act(.rename) } }
                Button("Copy Path") { Pasteboard.copy(names.map(side.path(of:)).joined(separator: "\n")) }
                Divider()
                Button("Delete", role: .destructive) { act(.delete) }
            } else {
                Button("New Folder…") { act(.newFolder) }
                Button("New File…") { act(.newFile) }
                Button("Refresh") { act(.refresh) }
            }
        } primaryAction: { _ in act(.open) }
        .alternatingRowBackgrounds(.disabled)
        .scrollContentBackground(.hidden)
        .focused(focused, equals: index)
        .onKeyPress(phases: .down) { press in key(press, rows: rows, proxy: proxy) }
        .onDeleteCommand { back(rows, proxy: proxy) }
        .quickLookPreview($looking)
        .onChange(of: side.selection) { if looking != nil { Task { await lookAt(rows) } } }
        .task(id: side.typed) {
            guard !side.typed.isEmpty, (try? await Task.sleep(for: .seconds(1.5))) != nil else { return }
            side.typed = ""
        }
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
    private func key(_ press: KeyPress, rows: [FileEntry], proxy: ScrollViewProxy) -> KeyPress.Result {
        let plain = press.modifiers.subtracting([.function, .numericPad]).isEmpty
        switch press.key {
        case .tab where plain || press.modifiers == .shift:
            focused.wrappedValue = 1 - index
            return .handled
        case .return where plain:
            act(.open)
            return .handled
        case .delete where plain:
            back(rows, proxy: proxy)
            return .handled
        case .escape where plain && !(side.typed.isEmpty && side.selection.isEmpty):
            side.typed = ""
            side.selection = []
            return .handled
        case .space where plain:
            if looking == nil { Task { await lookAt(rows) } } else { looking = nil }
            return .handled
        case .upArrow where press.modifiers == .shift, .downArrow where press.modifiers == .shift:
            extend(rows, by: press.key == .upArrow ? -1 : 1, proxy: proxy)
            return .handled
        default: break
        }
        let fkeys: [Character: FilesView.Action] = [
            "\u{F706}": .open, "\u{F707}": .keep, "\u{F708}": .copy, "\u{F709}": .move, "\u{F70A}": .newFolder, "\u{F70B}": .delete,
            "\u{F727}": .mark,
        ]
        if let action = fkeys[press.key.character] {
            if action == .mark { mark(rows) } else if action == .move, press.modifiers.contains(.shift) { act(.rename) } else { act(action) }
            return .handled
        }
        guard plain || press.modifiers == .shift, let character = press.characters.first, !character.isWhitespace,
              character.isLetter || character.isNumber || character.isPunctuation else { return .ignored }
        side.typed += String(character)
        jump(rows, proxy: proxy)
        return .handled
    }

    /// Adds the row under the cursor to the selection and moves on, as Total Commander's Insert does.
    private func mark(_ rows: [FileEntry]) {
        let indices = rows.indices.filter { side.selection.contains(rows[$0].name) }
        guard let last = indices.max() else { if let first = rows.first { side.selection = [first.name] }; return }
        if last + 1 < rows.count { side.selection.insert(rows[last + 1].name) }
    }

    /// A row dragged out: a Mac file as itself, for Finder to copy or move as its own; another
    /// Machine's fetched through a Transfer when the drop asks for it.
    private func provider(_ entry: FileEntry) -> NSItemProvider {
        let names = side.selection.contains(entry.name) ? side.selection : [entry.name]
        FilesDrag.current = (side.machine, names.sorted().map(side.path(of:)))
        let path = side.path(of: entry.name)
        let provider: NSItemProvider
        if side.files === MacFiles.shared {
            provider = NSItemProvider(contentsOf: URL(filePath: FilePaths.bare(path))) ?? NSItemProvider()
        } else {
            provider = NSItemProvider()
            let type = entry.folder ? UTType.folder : UTType(filenameExtension: (entry.name as NSString).pathExtension) ?? .data
            let (files, title) = (side.files, side.title)
            provider.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all) { done in
                Task { @MainActor in
                    let folder = FileManager.default.temporaryDirectory.appending(path: "Sesh drags/\(UUID().uuidString)")
                    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    Transfers.shared.start([path], from: files, named: title, into: folder.path, on: MacFiles.shared, named: "This Mac", move: false) {
                        let fetched = folder.appending(path: entry.name)
                        let found = FileManager.default.fileExists(atPath: fetched.path)
                        done(found ? fetched : nil, false, found ? nil : CocoaError(.fileReadUnknown))
                    }
                }
                return nil
            }
        }
        provider.suggestedName = entry.name
        return provider
    }

    /// The other Side's rows by their paths; files from Finder or another app by their URLs.
    private func dropped(_ providers: [NSItemProvider]) -> Bool {
        if let drag = FilesDrag.current, Set(drag.paths.map(FilePaths.name)) == Set(providers.compactMap(\.suggestedName)) {
            FilesDrag.current = nil
            drop(drag.paths, drag.machine)
            return true
        }
        let files = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !files.isEmpty else { return false }
        Task {
            var paths: [String] = []
            for file in files {
                let url = await withCheckedContinuation { done in _ = file.loadObject(ofClass: URL.self) { url, _ in done.resume(returning: url) } }
                if let url { paths.append(url.hasDirectoryPath ? url.path + "/" : url.path) }
            }
            drop(paths, nil)
        }
        return true
    }

    /// Shift and an arrow grow or shrink the selection from the row it started at, as in Finder.
    private func extend(_ rows: [FileEntry], by step: Int, proxy: ScrollViewProxy) {
        let names = rows.map(\.name)
        if lead.map({ !side.selection.contains($0) }) ?? true || side.selection.count == 1 {
            let picked = names.indices.filter { side.selection.contains(names[$0]) }
            let start = step < 0 ? picked.first : picked.last
            anchor = start.map { names[$0] } ?? names.first
            lead = anchor
        }
        guard let from = anchor.flatMap(names.firstIndex), let at = lead.flatMap(names.firstIndex) else { return }
        let to = min(max(at + step, 0), names.count - 1)
        lead = names[to]
        side.selection = Set(names[min(from, to)...max(from, to)])
        proxy.scrollTo(names[to])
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
    private func jump(_ rows: [FileEntry], proxy: ScrollViewProxy) {
        guard let found = match(rows) else { return }
        side.selection = [found.name]
        proxy.scrollTo(found.id)
    }

    private func match(_ rows: [FileEntry]) -> FileEntry? {
        let lower = side.typed.lowercased()
        return rows.first { $0.name.lowercased().hasPrefix(lower) }
    }

    /// Backspace takes back a typed character while a search shows, and otherwise goes up a folder.
    private func back(_ rows: [FileEntry], proxy: ScrollViewProxy) {
        guard !side.typed.isEmpty else { return act(.up) }
        side.typed.removeLast()
        if !side.typed.isEmpty { jump(rows, proxy: proxy) }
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

extension FileEntry: Identifiable {
    var id: String { name }
}
