import SwiftUI
import UniformTypeIdentifiers

/// Files on their way by drag or the pasteboard: where they are and their paths there.
struct FileDrag {
    var machine: String?
    var paths: [String]

    init(machine: String?, paths: [String]) {
        self.machine = machine
        self.paths = paths
    }

    /// Files of the Mac's own that Finder or another app put on `board`.
    init?(_ board: NSPasteboard) {
        let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else { return nil }
        paths = urls.map { url in
            let folder = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? url.hasDirectoryPath
            return FilePaths.bare(url.standardizedFileURL.path) + (folder ? "/" : "")
        }
    }
}

/// A Side's rows, in AppKit's table because SwiftUI's cannot take a drop on a row, show whether
/// it moves or copies, or centre a row.
struct FilesTable: NSViewRepresentable {
    @Environment(\.flavour) fileprivate var flavour
    @ObservedObject var side: FileSideModel
    let rows: [FileEntry]
    let focused: Bool
    let focus: (Bool) -> Void
    let key: (NSEvent) -> Bool
    let menu: () -> NSMenu
    let open: (_ inTab: Bool) -> Void
    let drop: (_ plan: FileDrop, _ machine: String?, _ folder: String) -> Void

    enum Column: String, CaseIterable {
        case name = "Name", size = "Size", modified = "Modified"

        func comparator(_ order: SortOrder) -> KeyPathComparator<FileEntry> {
            switch self {
            case .name: KeyPathComparator(\.name, comparator: .localizedStandard, order: order)
            case .size: KeyPathComparator(\.bytes, order: order)
            case .modified: KeyPathComparator(\.date, order: order)
            }
        }

        var width: CGFloat? {
            switch self {
            case .name: nil
            case .size: 80
            case .modified: 150
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let (scroll, table, coordinator) = (FilesScroll(), FilesTableView(), context.coordinator)
        for column in Column.allCases {
            let made = NSTableColumn(identifier: .init(column.rawValue))
            made.title = column.rawValue
            made.sortDescriptorPrototype = NSSortDescriptor(key: column.rawValue, ascending: true)
            if let width = column.width { (made.width, made.minWidth) = (width, width / 2) }
            if column == .size { made.headerCell.alignment = .right }
            table.addTableColumn(made)
        }
        table.style = .inset
        table.rowHeight = 24
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.allowsMultipleSelection = true
        table.allowsTypeSelect = false
        table.backgroundColor = .clear
        table.dataSource = coordinator
        table.delegate = coordinator
        table.coordinator = coordinator
        table.target = coordinator
        table.doubleAction = #selector(Coordinator.doubleClicked)
        table.registerForDraggedTypes([.fileURL] + NSFilePromiseReceiver.readableDraggedTypes.map { .init($0) })
        coordinator.table = table
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.tiled = { [weak coordinator] in coordinator?.settle() }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) { context.coordinator.sync(self) }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) { coordinator.keepOffset() }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        fileprivate var parent: FilesTable
        fileprivate weak var table: FilesTableView?
        private var rows: [FileEntry] = []
        private var flavour: Catppuccin.Flavour?
        /// The Side and folder last drawn, so that another one opens at its own place.
        private var drawn: (side: FileSideModel, place: FileSide)?
        /// Whether the table must still scroll to where its folder opens.
        private var fresh = false
        /// Whether the table is being brought in line with the Side, not changed by the user.
        private var syncing = false
        private var outside: (sequence: Int, drag: FileDrag?)?
        private var spring: (folder: String, task: Task<Void, Never>)?

        init(_ parent: FilesTable) { self.parent = parent }

        private var side: FileSideModel { parent.side }

        fileprivate func sync(_ parent: FilesTable) {
            guard let table else { return }
            let wasFocused = self.parent.focused && drawn != nil
            if let drawn, drawn.side !== parent.side { keepOffset() }
            self.parent = parent
            if drawn?.side !== side || drawn?.place != side.place { fresh = true }
            drawn = (side, side.place)
            syncing = true
            if rows != parent.rows || flavour != parent.flavour {
                (rows, flavour) = (parent.rows, parent.flavour)
                // Rows scroll under the column titles, which are clear on their own.
                if let titles = table.headerView?.superview as? NSClipView {
                    (titles.drawsBackground, titles.backgroundColor) = (true, NSColor(parent.flavour(.base)))
                }
                table.reloadData()
            }
            let selected = IndexSet(rows.indices.filter { side.selection.contains(rows[$0].name) })
            if selected != table.selectedRowIndexes { table.selectRowIndexes(selected, byExtendingSelection: false) }
            if let first = side.order.first, let column = Column.allCases.first(where: { $0.comparator(.forward).keyPath == first.keyPath }) {
                let sort = [NSSortDescriptor(key: column.rawValue, ascending: first.order == .forward)]
                if table.sortDescriptors != sort { table.sortDescriptors = sort }
            }
            syncing = false
            settle()
            if parent.focused, !wasFocused { takeFocus() }
        }

        fileprivate func takeFocus() {
            guard parent.focused else { return }
            DispatchQueue.main.async { [weak table] in table?.window?.makeFirstResponder(table) }
        }

        fileprivate func keepOffset() {
            guard let table, let clip = table.enclosingScrollView?.contentView else { return }
            drawn?.side.offset = clip.bounds.origin.y
        }

        /// Scrolls a folder just opened to the row to reveal, in the middle, or to where it was left,
        /// and otherwise brings a row to reveal into view.
        fileprivate func settle() {
            guard fresh || side.reveal != nil, let table, let scroll = table.enclosingScrollView else { return }
            let clip = scroll.contentView
            let height = clip.bounds.height - clip.contentInsets.top - clip.contentInsets.bottom
            guard height > 0 else { return }
            let row = side.reveal.flatMap { name in rows.firstIndex { $0.name == name } }
            guard fresh || row != nil else { return }
            let opened = fresh
            fresh = false
            var top = side.offset ?? -clip.contentInsets.top
            if let row {
                side.reveal = nil
                let rect = table.rect(ofRow: row)
                if !opened, rect.minY >= clip.bounds.minY + clip.contentInsets.top, rect.maxY <= clip.bounds.maxY { return }
                top = rect.midY - height / 2 - clip.contentInsets.top
            }
            var bounds = clip.bounds
            bounds.origin.y = top
            clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
            scroll.reflectScrolledClipView(clip)
        }

        // MARK: Rows

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ table: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard let column = column.flatMap({ Column(rawValue: $0.identifier.rawValue) }) else { return nil }
            let id = NSUserInterfaceItemIdentifier(column.rawValue)
            let cell = table.makeView(withIdentifier: id, owner: nil) as? FileCell ?? FileCell(column)
            cell.identifier = id
            let entry = rows[row]
            let quiet = NSColor(parent.flavour(.subtext0))
            switch column {
            case .name:
                cell.show(entry.name, colour: .labelColor, icon: entry.folder ? "folder.fill" : "doc",
                          tint: entry.folder ? NSColor(parent.flavour(.blue)) : quiet)
                cell.alphaValue = entry.name.hasPrefix(".") ? 0.6 : 1
            case .size: cell.show(entry.folder ? "—" : entry.size?.formatted(.byteCount(style: .file)) ?? "", colour: quiet)
            case .modified: cell.show(entry.modified?.formatted(date: .abbreviated, time: .shortened) ?? "", colour: quiet)
            }
            return cell
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !syncing, let table else { return }
            side.selection = Set(table.selectedRowIndexes.map { rows[$0].name })
        }

        func tableView(_ table: NSTableView, sortDescriptorsDidChange old: [NSSortDescriptor]) {
            guard !syncing, let sort = table.sortDescriptors.first, let column = sort.key.flatMap(Column.init) else { return }
            side.order = [column.comparator(sort.ascending ? .forward : .reverse)]
        }

        @objc fileprivate func doubleClicked() {
            guard let table, rows.indices.contains(table.clickedRow) else { return }
            side.selection = [rows[table.clickedRow].name]
            parent.open(NSEvent.modifierFlags.contains(.command))
        }

        // MARK: Dragging out

        /// A Mac file goes as itself, for Finder to copy or move; another Machine's is fetched when dropped.
        func tableView(_ table: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            let entry = rows[row]
            let path = side.path(of: entry.name)
            if side.machine == nil { return URL(filePath: FilePaths.bare(path)) as NSURL }
            let type = entry.folder ? UTType.folder : UTType(filenameExtension: (entry.name as NSString).pathExtension) ?? .data
            let promise = FilePromise(path: path, files: side.files, title: side.title)
            let provider = NSFilePromiseProvider(fileType: type.identifier, delegate: promise)
            // The provider holds its delegate only weakly.
            provider.userInfo = promise
            return provider
        }

        func tableView(_ table: NSTableView, draggingSession session: NSDraggingSession, willBeginAt point: NSPoint, forRowIndexes indexes: IndexSet) {
            self.table?.dragged = FileDrag(machine: side.machine, paths: indexes.map { side.path(of: rows[$0].name) })
            table.setDraggingSourceOperationMask([.copy, .move, .generic], forLocal: true)
            table.setDraggingSourceOperationMask(side.machine == nil ? [.copy, .move, .generic, .link] : .copy, forLocal: false)
        }

        func tableView(_ table: NSTableView, draggingSession session: NSDraggingSession, endedAt point: NSPoint, operation: NSDragOperation) {
            self.table?.dragged = nil
            guard !operation.isDisjoint(with: [.move, .generic]) else { return }
            // Finder says the drop is done before it has moved the files.
            Task { [side] in
                try? await Task.sleep(for: .seconds(1))
                await side.refresh()
            }
        }

        // MARK: Dropping in

        func tableView(_ table: NSTableView, validateDrop info: NSDraggingInfo, proposedRow: Int, proposedDropOperation: NSTableView.DropOperation) -> NSDragOperation {
            let target = target(of: info)
            table.setDropRow(target.row ?? -1, dropOperation: .on)
            let drag = drag(info)
            let itself = drag?.machine == side.machine && drag?.paths.contains(target.folder) == true
            hover(target.row == nil || itself ? nil : target.folder)
            guard let plan = plan(info, into: target.folder) else { return [] }
            guard plan.move else { return .copy }
            return info.draggingSourceOperationMask.contains(.move) ? .move : .generic
        }

        func tableView(_ table: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
            hover(nil)
            let folder = target(of: info).folder
            guard let drag = drag(info), let plan = plan(info, into: folder) else { return false }
            parent.drop(plan, drag.machine, folder)
            return true
        }

        /// The folder row under the pointer, else the Side's own folder.
        private func target(of info: NSDraggingInfo) -> (row: Int?, folder: String) {
            guard let table else { return (nil, side.folder) }
            let row = table.row(at: table.convert(info.draggingLocation, from: nil))
            guard rows.indices.contains(row), rows[row].folder else { return (nil, side.folder) }
            return (row, side.path(of: rows[row].name))
        }

        private func drag(_ info: NSDraggingInfo) -> FileDrag? {
            if let source = info.draggingSource as? FilesTableView { return source.dragged }
            if let outside, outside.sequence == info.draggingSequenceNumber { return outside.drag }
            let drag = FileDrag(info.draggingPasteboard)
            outside = (info.draggingSequenceNumber, drag)
            return drag
        }

        private func plan(_ info: NSDraggingInfo, into folder: String) -> FileDrop? {
            guard let drag = drag(info), let first = drag.paths.first, side.files.writable(folder) else { return nil }
            let (keys, allowed) = (NSEvent.modifierFlags, info.draggingSourceOperationMask)
            let volume = { (path: String) in
                (try? URL(filePath: FilePaths.bare(path)).resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
            }
            let same = drag.machine == side.machine
            let near = same && (side.machine != nil || volume(first).map { $0 == volume(folder) } == true)
            let movable = !allowed.isDisjoint(with: [.move, .generic]) && FileMachines.files(drag.machine).writable(FilePaths.parent(first))
            let plan = FileDrop.plan(drag.paths, into: folder, sameMachine: same, near: near, movable: movable,
                                     option: keys.contains(.option), command: keys.contains(.command))
            return plan.flatMap { $0.move || allowed.contains(.copy) ? $0 : nil }
        }

        /// Opens a folder the drag rests on for a second, as Finder's spring-loaded folders do.
        fileprivate func hover(_ folder: String?) {
            guard folder != spring?.folder else { return }
            spring?.task.cancel()
            spring = folder.map { folder in
                (folder, Task { [side] in
                    guard (try? await Task.sleep(for: .seconds(1))) != nil else { return }
                    await side.go(folder)
                })
            }
        }
    }
}

private final class FilesScroll: NSScrollView {
    var tiled: () -> Void = {}

    override func tile() {
        super.tile()
        tiled()
    }
}

private final class FilesTableView: NSTableView {
    weak var coordinator: FilesTable.Coordinator?
    /// What is being dragged from here, kept while the Side opens other folders under the drag.
    var dragged: FileDrag?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { coordinator?.takeFocus() }
    }

    override func becomeFirstResponder() -> Bool {
        defer { report(true) }
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        defer { report(false) }
        return super.resignFirstResponder()
    }

    /// Later, since the focus can move while SwiftUI is updating.
    private func report(_ focused: Bool) {
        DispatchQueue.main.async { [weak coordinator] in coordinator?.parent.focus(focused) }
    }

    override func keyDown(with event: NSEvent) {
        if coordinator?.parent.key(event) != true { super.keyDown(with: event) }
    }

    /// A right click picks the row under it unless it is picked already, so the menu acts on what it shows.
    override func menu(for event: NSEvent) -> NSMenu? {
        window?.makeFirstResponder(self)
        let row = row(at: convert(event.locationInWindow, from: nil))
        if row < 0 { deselectAll(nil) } else if !isRowSelected(row) { selectRowIndexes([row], byExtendingSelection: false) }
        return coordinator?.parent.menu()
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        super.draggingExited(sender)
        coordinator?.hover(nil)
    }
}

private final class FileCell: NSTableCellView {
    private let label = NSTextField(labelWithString: "")
    private var colour = NSColor.labelColor
    private var tint = NSColor.labelColor

    init(_ column: FilesTable.Column) {
        super.init(frame: .zero)
        label.font = column == .name ? .systemFont(ofSize: Metric.note) : .monospacedDigitSystemFont(ofSize: Metric.note, weight: .regular)
        label.alignment = column == .size ? .right : .natural
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentHuggingPriority(.init(1), for: .horizontal)
        let icon = NSImageView()
        icon.isHidden = column != .name
        let stack = NSStackView(views: [icon, label])
        stack.spacing = Metric.gap
        stack.distribution = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: Metric.title),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        (textField, imageView) = (label, icon)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func show(_ text: String, colour: NSColor, icon: String? = nil, tint: NSColor = .labelColor) {
        label.stringValue = text
        imageView?.image = icon.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        (self.colour, self.tint) = (colour, tint)
        paint()
    }

    override var backgroundStyle: NSView.BackgroundStyle { didSet { paint() } }

    private func paint() {
        let picked = backgroundStyle == .emphasized
        label.textColor = picked ? .alternateSelectedControlTextColor : colour
        imageView?.contentTintColor = picked ? .alternateSelectedControlTextColor : tint
    }
}

/// Another Machine's file dragged out of Sesh, fetched through a Transfer once it is dropped.
private final class FilePromise: NSObject, NSFilePromiseProviderDelegate {
    let path: String
    let files: FileSystem
    let title: String

    init(path: String, files: FileSystem, title: String) {
        self.path = path
        self.files = files
        self.title = title
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType type: String) -> String { FilePaths.name(path) }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
        Task { @MainActor [path, files, title] in
            let folder = FileManager.default.temporaryDirectory.appending(path: "Sesh drags/\(UUID().uuidString)")
            do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) } catch { return completionHandler(error) }
            Transfers.shared.start([path], from: files, named: title, into: folder.path, on: MacFiles.shared, named: "This Mac", move: false) {
                defer { try? FileManager.default.removeItem(at: folder) }
                do {
                    try FileManager.default.moveItem(at: folder.appending(path: FilePaths.name(path)), to: url)
                    completionHandler(nil)
                } catch {
                    completionHandler(error)
                }
            }
        }
    }
}

/// A context menu built from titles and what they do.
final class ActionMenu: NSMenu {
    private final class Item: NSMenuItem {
        var act: () -> Void = {}
        @objc func run() { act() }
    }

    func add(_ title: String, _ act: @escaping () -> Void) {
        let item = Item(title: title, action: #selector(Item.run), keyEquivalent: "")
        item.target = item
        item.act = act
        addItem(item)
    }

    func divide() { addItem(.separator()) }
}
