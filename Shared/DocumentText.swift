import Foundation
import UniformTypeIdentifiers

/// A Document's text as its Tab shows and edits it: Markdown kept in the Vault, or a file on a
/// machine that the Vault remembers the last text of. Edits to a file go to the file itself
/// (ADR 0008).
@MainActor
final class DocumentText: ObservableObject {
    @Published var text = "" { didSet { if loaded { keep(dirty ? text : "") } } }
    /// The file's text when last read or written; what a save expects to find there.
    @Published private(set) var base: String?
    @Published private(set) var loaded = false
    @Published var unreachable: String?
    @Published var clash: String?
    @Published private(set) var saving = false
    @Published private(set) var image: PlatformImage?
    /// A file that is not text, which the Mac previews from a local copy.
    @Published private(set) var binary = false
    /// That local copy, once fetched.
    @Published var copy: URL?
    /// How far the copy has come, while it is being fetched.
    @Published var fetching: Double?
    /// The size of a file too large to fetch without asking.
    @Published var large: Int64?
    /// Whether only the first `shown` bytes of a long text file were read, so it cannot be saved.
    @Published private(set) var cut = false
    static let shown = 20 << 20

    let vault: Vault
    private(set) var id: String
    /// Unsaved edits, kept across restarts: what `keep` saved before, and how to save them.
    var kept = ""
    /// The Vault Document's seq when its text was read, which a save builds on.
    private var started: Int?
    var keep: (String) -> Void = { _ in }

    /// A file a folder's browser shows, which no Record remembers.
    private var loose: (path: String, machine: Machine)?
    /// How to read and write a file on a machine that runs no commands, such as an iPhone.
    private(set) var source: Source?

    struct Source {
        let read: () async throws -> Data
        let write: (Data) async throws -> Void
        /// The Mac's own handle on the files behind it.
        var files: AnyObject?
    }
    /// Where its browser was left, which outlives the browser when the user switches Tabs.
    var browsed: (folder: String, picked: String?, files: [String: DocumentText])?
    /// Where its Tab was scrolled to, for the Tab to come back to.
    var scrolled = CGPoint.zero

    init(vault: Vault, id: String) {
        self.vault = vault
        self.id = id
    }

    init(vault: Vault, path: String, machine: Machine, source: Source? = nil) {
        self.vault = vault
        id = ""
        loose = (path, machine)
        self.source = source
    }

    /// Makes a loose file a Document of `task`, as a kept Preview becomes; one with a `source` cannot be.
    func adopt(task: String) -> Record? {
        guard let loose, source == nil else { return nil }
        let alias = loose.machine.alias
        let record = vault.children(.document, task: task).first { $0.body.path == loose.path && $0.body.machine == alias }
            ?? vault.create(.document, .init(title: (loose.path as NSString).lastPathComponent, task: task, machine: alias, path: loose.path))
        id = record.id
        self.loose = nil
        if let base { remember(base) }
        return record
    }

    /// Whether the file can become a Document of its Task.
    var adoptable: Bool { loose != nil && source == nil }

    var record: Record? { loose == nil ? vault.records[id] : nil }
    var path: String? { loose?.path ?? record?.body.path }
    var machine: Machine { loose?.machine ?? TaskActions.machine(record?.body.machine) }
    /// A folder, which its Tab browses rather than shows.
    var folder: Bool { path?.hasSuffix("/") == true }
    var dirty: Bool { loaded && text != (path == nil ? record?.body.text ?? "" : base ?? record?.body.text ?? "") }
    private var ext: String? { path.map { ($0 as NSString).pathExtension.lowercased() } }
    var markdown: Bool { ext.map { ["md", "markdown"].contains($0) } ?? true }
    var html: Bool { ext.map { ["html", "htm"].contains($0) } ?? false }
    var picture: Bool { ext.map { ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tiff", "bmp"].contains($0) } ?? false }
    /// Any other text file, which opens straight in the code editor.
    var code: Bool { !markdown && !html && !picture }
    /// A file is read-only while its machine cannot be reached or it is not text.
    var editable: Bool { !picture && !binary && !cut && unreachable == nil && loaded }

    private static let binary: Int32 = 3

    func load() async {
        await read()
        loaded = true
        if !kept.isEmpty, editable { text = kept }
        kept = ""
    }

    private func read() async {
        guard let path else {
            guard let record else { return }
            started = record.seq
            return text = record.body.text ?? ""
        }
        #if os(macOS)
        if !picture, Self.opaque(path) { return (binary, unreachable) = (true, nil) }
        #endif
        if let source { return await read(path, from: source) }
        if picture {
            image = await machine.read(path).flatMap(PlatformImage.init(data:))
            unreachable = image == nil ? "\((path as NSString).lastPathComponent) could not be read from \(machine.title)." : nil
            return
        }
        // An image or other binary, laid out as text, would hang the app on every launch.
        let file = shellPath(path)
        let ran = await machine.run("if [ -s \(file) ] && ! grep -qI . \(file); then exit \(Self.binary); fi; head -c \(Self.shown + 1) -- \(file)")
        if ran.status == Self.binary {
            #if os(macOS)
            (binary, unreachable) = (true, nil)
            #else
            unreachable = "\((path as NSString).lastPathComponent) is not a text file, so Sesh does not show it."
            #endif
        } else if ran.ok {
            show(Data(ran.out.utf8))
        } else {
            text = record?.body.text ?? ""
            unreachable = "Showing the last copy Sesh saw: \(machine.title) could not be read (\(ran.problem))."
        }
    }

    /// A file whose kind says it is not text, such as a video or a PDF, so reading it as text would be wasted.
    static func opaque(_ path: String) -> Bool {
        guard let type = UTType(filenameExtension: (path as NSString).pathExtension), !type.isDynamic else { return false }
        return !type.conforms(to: .text)
    }

    private func read(_ path: String, from source: Source) async {
        let name = (path as NSString).lastPathComponent
        do {
            let data = try await source.read()
            if picture {
                image = PlatformImage(data: data)
                unreachable = image == nil ? "\(name) is not a picture Sesh can show." : nil
            } else if !data.prefix(8192).contains(0) {
                show(data)
            } else {
                (binary, unreachable) = (true, nil)
            }
        } catch {
            unreachable = error.localizedDescription
        }
    }

    /// Shows a file's text, cut to its first `shown` bytes; the Vault keeps only a whole one.
    private func show(_ data: Data) {
        cut = data.count > Self.shown
        let read = String(decoding: data.prefix(Self.shown), as: UTF8.self)
        (text, base, unreachable) = (read, read, nil)
        if !cut, source == nil { remember(read) }
    }

    func write(force: Bool) async {
        defer { keep(dirty ? text : "") }
        guard let path else {
            guard var record else { return }
            record.body.text = text
            record.body.edited = Int64(Date().timeIntervalSince1970 * 1000)
            vault.write(record, base: started)
            started = vault.records[id]?.seq
            return
        }
        saving = true
        defer { saving = false }
        if let source {
            do {
                if !force, let now = try? await source.read(), let now = String(data: now, encoding: .utf8), now != base { return clash = now }
                try await source.write(Data(text.utf8))
                (unreachable, base) = (nil, text)
            } catch {
                unreachable = "Not saved: \(error.localizedDescription)"
            }
            return
        }
        if !force {
            let now = await machine.run("cat -- \(shellPath(path))")
            if now.ok, now.out != base { return clash = now.out }
        }
        let put = await machine.put(Data(text.utf8), to: path)
        guard put.ok else { return unreachable = "Not saved: \(put.problem)" }
        unreachable = nil
        base = text
        remember(text)
    }

    /// Gives up the edits for what the file holds now.
    func takeClash() {
        guard let clash else { return }
        text = clash
        base = clash
        remember(clash)
    }

    /// The Vault keeps the file's last text, for reading it when the machine is off.
    private func remember(_ seen: String) {
        guard var record, record.body.text != seen else { return }
        record.body.text = seen
        record.body.edited = Int64(Date().timeIntervalSince1970 * 1000)
        vault.write(record)
    }
}
