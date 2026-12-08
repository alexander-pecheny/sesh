import CryptoKit
import QuickLookThumbnailing
import QuickLookUI
import SwiftUI
import UniformTypeIdentifiers

extension DocumentText {
    /// Files larger than this ask before they are fetched to preview.
    static let askAbove: Int64 = 100 << 20

    /// The Machine's files behind the Document: its own source's, else its machine's.
    var fileSystem: FileSystem {
        (source?.files as? FileSystem) ?? FileMachines.files(machine.alias)
    }

    /// Brings the file to the Mac for Quick Look, from a cache kept by its size and time, asking
    /// first above `askAbove` unless `confirmed`.
    func fetchCopy(confirmed: Bool) async {
        guard let path, copy == nil, fetching == nil else { return }
        let files = fileSystem
        if files === MacFiles.shared { return copy = URL(filePath: path) }
        do {
            let entry = try await files.list(FilePaths.parent(path)).entries.first { $0.name == FilePaths.name(path) }
            let size = entry?.size ?? 0
            if size > Self.askAbove, !confirmed { return large = size }
            large = nil
            fetching = 0
            defer { fetching = nil }
            copy = try await PreviewCache.copy(of: path, on: machine.alias ?? "", from: files, entry: entry) { [weak self] done in
                self?.fetching = size > 0 ? Double(done) / Double(size) : nil
            }
        } catch {
            unreachable = error.localizedDescription
        }
    }

}

/// Copies of files on other Machines, fetched to preview them, kept under a cap.
enum PreviewCache {
    static let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appending(path: Bundle.main.bundleIdentifier ?? "Sesh").appending(path: "previews")
    private static let cap: Int64 = 2 << 30

    /// The file's copy here, fetched unless one of the same size and time is kept already.
    static func copy(of path: String, on machine: String, from files: FileSystem, entry: FileEntry?,
                     progress: @escaping (Int64) -> Void = { _ in }) async throws -> URL {
        let key = "\(machine)\n\(path)\n\(entry?.size ?? 0)\n\(entry?.modified?.timeIntervalSince1970 ?? 0)"
        let folder = folder.appending(path: SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined())
        let target = folder.appending(path: FilePaths.name(path))
        if FileManager.default.fileExists(atPath: target.path) { return target }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let partial = folder.appending(path: ".partial")
        try await files.read(path, into: partial, progress: progress)
        try FileManager.default.moveItem(at: partial, to: target)
        trim()
        return target
    }

    /// Drops the oldest copies once all of them pass the cap.
    static func trim() {
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .contentAccessDateKey]
        let manager = FileManager.default
        guard let entries = manager.enumerator(at: folder, includingPropertiesForKeys: Array(keys)) else { return }
        var files: [(URL, Int64, Date)] = []
        for case let url as URL in entries {
            guard let values = try? url.resourceValues(forKeys: keys), let size = values.totalFileAllocatedSize else { continue }
            files.append((url, Int64(size), values.contentAccessDate ?? .distantPast))
        }
        var total = files.reduce(0) { $0 + $1.1 }
        for (url, size, _) in files.sorted(by: { $0.2 < $1.2 }) where total > cap {
            try? manager.removeItem(at: url.deletingLastPathComponent())
            total -= size
        }
    }
}

/// What the Preview shows for a file that is not text: Quick Look, the question before a large
/// fetch, its progress, or the first bytes of a file Quick Look does not know.
struct BinaryView: View {
    @Environment(\.flavour) private var flavour
    @ObservedObject var document: DocumentText
    /// Whether Quick Look can draw the file itself rather than only its icon.
    @State private var drawable: Bool?

    var body: some View {
        Group {
            if let large = document.large {
                VStack(spacing: Metric.pad) {
                    Image(systemName: "doc").font(.largeTitle).foregroundStyle(flavour(.subtext0))
                    Text(FilePaths.name(document.path ?? "")).font(.headline)
                    Text("\(large.formatted(.byteCount(style: .file))) on \(document.fileSystemTitle)").foregroundStyle(flavour(.subtext0))
                    Button("Fetch and Preview") { Task { await document.fetchCopy(confirmed: true) } }
                }
            } else if let fetching = document.fetching {
                VStack(spacing: Metric.pad) {
                    ProgressView(value: fetching).frame(width: 240)
                    Text("Fetching \(FilePaths.name(document.path ?? ""))").foregroundStyle(flavour(.subtext0))
                }
            } else if let copy = document.copy, let drawable {
                if drawable { QuickLook(url: copy) } else { HexView(url: copy) }
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { await document.fetchCopy(confirmed: false) }
        .task(id: document.copy) {
            guard let copy = document.copy else { return }
            drawable = await Self.drawable(copy)
        }
    }

    /// Quick Look has something to draw for a file when it can make a thumbnail that is not an icon.
    static func drawable(_ url: URL) async -> Bool {
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 64, height: 64), scale: 1, representationTypes: .thumbnail)
        return (try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)) != nil
    }
}

extension DocumentText {
    var fileSystemTitle: String {
        if let udid = (source?.files as? PhoneFiles).map(\.udid) { return Phones.shared.name(of: udid) }
        return machine.title
    }
}

private struct QuickLook: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal) ?? QLPreviewView()
        view.autostarts = true
        return view
    }

    func updateNSView(_ view: QLPreviewView, context: Context) {
        if (view.previewItem as? URL) != url { view.previewItem = url as NSURL }
    }

    static func dismantleNSView(_ view: QLPreviewView, coordinator: ()) { view.close() }
}

/// The first 64 KB of a file, sixteen bytes a line, as offset, hex and the bytes as text.
private struct HexView: View {
    @Environment(\.flavour) private var flavour
    let url: URL
    @State private var lines: [String] = []
    private static let shown = 64 << 10

    var body: some View {
        ScrollView([.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(lines.indices, id: \.self) { Text(lines[$0]) }
            }
            .font(.system(size: Metric.note, design: .monospaced))
            .foregroundStyle(flavour(.text))
            .textSelection(.enabled)
            .padding(Metric.wide)
        }
        .defaultScrollAnchor(.topLeading)
        .task {
            guard let handle = try? FileHandle(forReadingFrom: url) else { return }
            defer { try? handle.close() }
            lines = Self.dump((try? handle.read(upToCount: Self.shown)) ?? Data())
        }
    }

    static func dump(_ data: Data) -> [String] {
        stride(from: 0, to: data.count, by: 16).map { offset in
            let row = data[data.startIndex + offset ..< data.startIndex + min(offset + 16, data.count)]
            let hex = row.map { String(format: "%02x", $0) }.joined(separator: " ")
            let text = String(row.map { (32...126).contains($0) ? Character(UnicodeScalar($0)) : "." })
            return String(format: "%08x  ", offset) + hex.padding(toLength: 47, withPad: " ", startingAt: 0) + "  " + text
        }
    }
}
