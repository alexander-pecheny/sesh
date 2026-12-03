import SwiftUI

/// Copies and moves of files between Machines, downloads to the Mac included, running in the
/// background and listed until cleared.
@MainActor
final class Transfers: ObservableObject {
    static let shared = Transfers()

    struct Item: Identifiable {
        enum State: Equatable {
            case running
            /// Finished; a download names where it landed.
            case done(URL?)
            case failed(String)
        }

        let id = UUID()
        let title: String
        let route: String
        var done: Int64 = 0
        var total: Int64?
        var state = State.running

        var running: Bool { state == .running }
        var fraction: Double? { total.flatMap { $0 > 0 ? min(Double(done) / Double($0), 1) : nil } }
    }

    @Published private(set) var items: [Item] = []
    private var tasks: [UUID: Task<Void, Never>] = [:]

    var running: [Item] { items.filter(\.running) }
    var fraction: Double? {
        let running = running
        guard !running.isEmpty, running.allSatisfy({ $0.total != nil }) else { return nil }
        let total = running.reduce(0) { $0 + ($1.total ?? 0) }
        return total > 0 ? Double(running.reduce(0) { $0 + $1.done }) / Double(total) : nil
    }

    /// Copies or moves `paths` into `folder`, numbering any name taken there, then calls `finished`.
    func start(_ paths: [String], from source: FileSystem, named from: String, into folder: String, on target: FileSystem,
               named to: String, move: Bool, finished: @escaping () -> Void = {}) {
        guard !paths.isEmpty else { return }
        let title = paths.count == 1 ? FilePaths.name(paths[0]) : "\(paths.count) items"
        let item = Item(title: (move ? "Moving " : "Copying ") + title, route: from == to ? "on \(from)" : "\(from) to \(to)")
        run(item, finished: finished) { [unowned self] report in
            let taken = Set(try await target.list(folder).entries.map(\.name))
            var named = taken
            let pairs = paths.map { path in
                let name = FilePaths.free(FilePaths.name(path), taken: named)
                named.insert(name)
                return (path, FilePaths.join(folder, name) + (path.hasSuffix("/") ? "/" : ""))
            }
            if source === target {
                for (path, destination) in pairs {
                    if move { try await source.move(path, to: destination) } else { try await source.copy(path, to: destination) }
                }
                return nil
            }
            let plan = try await Self.plan(pairs, in: source)
            update(item.id) { $0.total = plan.reduce(0) { $0 + $1.size } }
            var sent: Int64 = 0
            for step in plan {
                try Task.checkCancellation()
                if step.folder {
                    try await target.makeFolder(step.to)
                    continue
                }
                try await Self.carry(step.from, from: source, to: step.to, on: target) { report(sent + $0) }
                sent += step.size
            }
            if move { try await source.delete(paths) }
            return nil
        }
    }

    /// Fetches a file or folder into the Mac's Downloads and shows it in Finder.
    func download(_ path: String, from source: FileSystem, named from: String) {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let item = Item(title: "Downloading " + FilePaths.name(path), route: "\(from) to Downloads")
        run(item) { [unowned self] report in
            let taken = Set((try? FileManager.default.contentsOfDirectory(atPath: downloads.path)) ?? [])
            let name = FilePaths.free(FilePaths.name(path), taken: taken)
            let target = downloads.path + "/" + name + (path.hasSuffix("/") ? "/" : "")
            let plan = try await Self.plan([(path, target)], in: source)
            update(item.id) { $0.total = plan.reduce(0) { $0 + $1.size } }
            var sent: Int64 = 0
            for step in plan {
                if step.folder { try await MacFiles.shared.makeFolder(step.to); continue }
                try await Self.carry(step.from, from: source, to: step.to, on: MacFiles.shared) { report(sent + $0) }
                sent += step.size
            }
            let url = URL(filePath: FilePaths.bare(target))
            NSWorkspace.shared.activateFileViewerSelecting([url])
            return url
        }
    }

    func cancel(_ id: UUID) { tasks.removeValue(forKey: id)?.cancel() }
    func clear() { items.removeAll { !$0.running } }

    private func run(_ item: Item, finished: @escaping () -> Void = {},
                     work: @escaping (@escaping (Int64) -> Void) async throws -> URL?) {
        items.insert(item, at: 0)
        let id = item.id
        tasks[id] = Task { [weak self] in
            let report: (Int64) -> Void = { done in self?.update(id) { $0.done = done } }
            let state: Item.State
            do {
                state = .done(try await work(report))
            } catch is CancellationError {
                state = .failed("Cancelled.")
            } catch {
                state = Task.isCancelled ? .failed("Cancelled.") : .failed(error.localizedDescription)
            }
            self?.tasks[id] = nil
            self?.update(id) {
                $0.state = state
                if case .done = state, let total = $0.total { $0.done = total }
            }
            finished()
        }
    }

    private func update(_ id: UUID, _ change: (inout Item) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[index])
    }

    /// One folder to make or file to copy, parents before what they hold.
    private struct Step {
        let from: String
        let to: String
        let folder: Bool
        let size: Int64
    }

    private static func plan(_ pairs: [(String, String)], in source: FileSystem) async throws -> [Step] {
        var steps: [Step] = []
        for (from, to) in pairs {
            guard from.hasSuffix("/") else {
                let size = try await source.list(FilePaths.parent(from)).entries.first { $0.name == FilePaths.name(from) }?.size
                steps.append(Step(from: from, to: to, folder: false, size: size ?? 0))
                continue
            }
            steps.append(Step(from: from, to: to, folder: true, size: 0))
            let inside = try await source.list(from).entries.map { entry in
                (FilePaths.join(from, entry.name) + (entry.folder ? "/" : ""), FilePaths.join(to, entry.name) + (entry.folder ? "/" : ""))
            }
            steps += try await plan(inside, in: source)
        }
        return steps
    }

    /// One file from one Machine to another, through a local copy unless either end is the Mac.
    private static func carry(_ path: String, from source: FileSystem, to target: String, on machine: FileSystem,
                              progress: @escaping (Int64) -> Void) async throws {
        if source === MacFiles.shared { return try await machine.write(URL(filePath: path), to: target, progress: progress) }
        if machine === MacFiles.shared { return try await source.read(path, into: URL(filePath: target), progress: progress) }
        let local = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: local) }
        try await source.read(path, into: local) { progress($0 / 2) }
        let size = (try? FileManager.default.attributesOfItem(atPath: local.path)[.size] as? Int64) ?? 0
        try await machine.write(local, to: target) { progress(size / 2 + $0 / 2) }
    }
}

/// The toolbar's Transfers button: a ring that fills while anything runs, opening the list.
struct TransfersButton: View {
    @ObservedObject private var transfers = Transfers.shared
    @State private var open = false

    var body: some View {
        if !transfers.items.isEmpty {
            Button { open.toggle() } label: {
                ZStack {
                    if !transfers.running.isEmpty {
                        Circle().stroke(.secondary.opacity(0.3), lineWidth: 2)
                        if let fraction = transfers.fraction {
                            Circle().trim(from: 0, to: fraction).stroke(.tint, style: StrokeStyle(lineWidth: 2, lineCap: .round)).rotationEffect(.degrees(-90))
                        } else {
                            ProgressView().controlSize(.small)
                        }
                    }
                    Image(systemName: "arrow.left.arrow.right").imageScale(.small)
                }
                .frame(width: Metric.control * 0.7, height: Metric.control * 0.7)
            }
            .help("Transfers")
            .accessibilityLabel("Transfers")
            .popover(isPresented: $open, arrowEdge: .bottom) {
                ScrollView {
                    VStack(alignment: .leading, spacing: Metric.pad) {
                        ForEach(transfers.items) { TransferRow(item: $0) }
                    }
                    .padding(Metric.pad)
                }
                .frame(width: 360)
                .frame(maxHeight: 480)
                .safeAreaInset(edge: .bottom) {
                    if transfers.items.contains(where: { !$0.running }) {
                        Button("Clear Finished") { transfers.clear() }.buttonStyle(.link).font(.ui(Metric.small)).padding(Metric.gap)
                    }
                }
            }
        }
    }
}

private struct TransferRow: View {
    @Environment(\.flavour) private var flavour
    let item: Transfers.Item

    var body: some View {
        VStack(alignment: .leading, spacing: Metric.tiny) {
            HStack {
                Text(item.title).lineLimit(1).truncationMode(.middle)
                Spacer()
                switch item.state {
                case .running:
                    Button("Cancel", systemImage: "xmark.circle.fill") { Transfers.shared.cancel(item.id) }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                case .done(let url?):
                    Button("Show in Finder", systemImage: "magnifyingglass.circle.fill") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                default: EmptyView()
                }
            }
            if item.running, let fraction = item.fraction { ProgressView(value: fraction) }
            Text(caption).monospacedDigit().foregroundStyle(failed ? flavour(.red) : flavour(.subtext0)).lineLimit(2)
        }
        .font(.ui(Metric.small))
    }

    private var failed: Bool { if case .failed = item.state { true } else { false } }

    private var caption: String {
        let size = { (bytes: Int64) in bytes.formatted(.byteCount(style: .file)) }
        switch item.state {
        case .running: return item.total.map { "\(size(item.done)) of \(size($0)), \(item.route)" } ?? "Starting, \(item.route)"
        case .done: return item.total.map { "\(size($0)), \(item.route)" } ?? "Done, \(item.route)"
        case .failed(let why): return why
        }
    }
}
