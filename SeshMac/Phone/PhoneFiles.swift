import Foundation

/// What went wrong talking to a phone, before it is put in words for the user.
enum PhoneError: Error {
    case wire(String)
    case gone
    case untrusted
    case locked
    case refused(String)
    case afc(UInt64)
}

/// An iPhone's or iPad's files: `/Media/` through AFC, with `DCIM` read-only, and `/Apps/`, one
/// folder per app that shares its Documents through Finder.
final class PhoneFiles: FileSystem {
    let udid: String
    var name: String
    private let link: Link

    init(udid: String, name: String) {
        self.udid = udid
        self.name = name
        link = Link(udid)
    }

    func start() async throws -> String { "/" }

    func list(_ folder: String) async throws -> (folder: String, entries: [FileEntry]) {
        let place = try Place(folder)
        let entries = try await run { link -> [FileEntry] in
            switch place {
            case .root: return ["Media", "Apps"].map { FileEntry(name: $0, folder: true) }
            case .apps: return try link.appNames().map { FileEntry(name: $0, folder: true) }
            default:
                let (afc, path) = try link.afc(place)
                return try afc.list(path).map { name in
                    let file = path + "/" + name
                    let info = try afc.info(file)
                    let folder = try info.folder || info.link.map { try afc.info($0.hasPrefix("/") ? $0 : path + "/" + $0).folder } == true
                    return FileEntry(name: name, folder: folder, size: folder ? nil : info.size, modified: info.modified)
                }
            }
        }
        return (place.path, entries)
    }

    func read(_ path: String, into local: URL, progress: @escaping (Int64) -> Void) async throws {
        let place = try Place(path)
        try await run { link in
            let (afc, file) = try link.afc(place)
            FileManager.default.createFile(atPath: local.path, contents: nil)
            let out = try FileHandle(forWritingTo: local)
            defer { try? out.close() }
            let handle = try afc.open(file, .read)
            defer { try? afc.close(handle) }
            var done: Int64 = 0
            while true {
                try Task.checkCancellation()
                let chunk = try afc.read(handle, AFC.chunk)
                if chunk.isEmpty { break }
                try out.write(contentsOf: chunk)
                done += Int64(chunk.count)
                DispatchQueue.main.async { [done] in progress(done) }
            }
        }
    }

    func write(_ local: URL, to path: String, progress: @escaping (Int64) -> Void) async throws {
        let place = try changeable(path)
        try await run { link in
            let (afc, file) = try link.afc(place)
            let input = try FileHandle(forReadingFrom: local)
            defer { try? input.close() }
            let handle = try afc.open(file, .write)
            defer { try? afc.close(handle) }
            var done: Int64 = 0
            while let chunk = try input.read(upToCount: AFC.chunk), !chunk.isEmpty {
                try Task.checkCancellation()
                try afc.write(handle, chunk)
                done += Int64(chunk.count)
                DispatchQueue.main.async { [done] in progress(done) }
            }
        }
    }

    func makeFolder(_ path: String) async throws {
        let place = try changeable(path)
        try await run { try $0.afc(place).0.makeFolder(place.inner) }
    }

    func move(_ path: String, to target: String) async throws {
        let (from, to) = (try changeable(path), try changeable(target))
        guard from.service == to.service else {
            try await copy(path, to: target)
            return try await delete([path])
        }
        try await run { try $0.afc(from).0.rename(from.inner, to: to.inner) }
    }

    func copy(_ path: String, to target: String) async throws {
        let (from, to) = (try Place(path), try changeable(target))
        try await run { link in try link.copy(from, to) }
    }

    func delete(_ paths: [String]) async throws {
        let places = try paths.map(changeable)
        try await run { link in
            for place in places { try link.afc(place).0.remove(place.inner) }
        }
    }

    func exists(_ path: String) async -> Bool {
        guard let place = try? Place(path) else { return false }
        return (try? await run { link -> Bool in
            switch place {
            case .root, .apps: return true
            default:
                let (afc, file) = try link.afc(place)
                _ = try afc.info(file)
                return true
            }
        }) ?? false
    }

    func writable(_ path: String) -> Bool {
        switch try? Place(path) {
        case .media(let inner): inner != "/DCIM" && !inner.hasPrefix("/DCIM/")
        case .app: true
        default: false
        }
    }

    /// The place at `path` if the user may change it; a service's own root never can be.
    private func changeable(_ path: String) throws -> Place {
        let place = try Place(path)
        guard writable(path), place.inner != "/", place.inner != "/Documents" else {
            throw FileFailure("\(place.path) can't be changed on \(name).")
        }
        return place
    }

    private func run<T>(_ body: @escaping (isolated Link) throws -> T) async throws -> T {
        do {
            return try await link.run(body)
        } catch let error as PhoneError {
            throw FileFailure(message(error))
        }
    }

    private func message(_ error: PhoneError) -> String {
        switch error {
        case .gone: "\(name) isn't connected."
        case .untrusted: "Unlock \(name) and tap Trust on it."
        case .locked: "Unlock \(name) to reach its files."
        case .wire(let why): "The connection to \(name) broke: \(why)."
        case .refused(let why): "\(name) refused: \(why)."
        case .afc(8): "That isn't on \(name) any more."
        case .afc(10): "\(name) doesn't allow that."
        case .afc(16): "Something with that name is already there."
        case .afc(18): "\(name) is out of space."
        case .afc(let code): "\(name) couldn't do that (AFC error \(code))."
        }
    }
}

/// Where a virtual path leads: the root, the Apps list, or a path inside Media or an app's
/// container.
enum Place: Equatable {
    case root
    case apps
    case media(String)
    case app(String, String)

    init(_ path: String) throws {
        let parts = path.split(separator: "/").map(String.init)
        let rest = parts.dropFirst(parts.first == "Apps" ? 2 : 1).map { "/" + $0 }.joined()
        switch (parts.first, parts.count) {
        case (nil, _): self = .root
        case ("Media", _): self = .media(rest.isEmpty ? "/" : rest)
        case ("Apps", 1): self = .apps
        case ("Apps", _): self = .app(parts[1], "/Documents" + rest)
        default: throw FileFailure("\(path) isn't a folder on the phone.")
        }
    }

    /// The path inside the service.
    var inner: String {
        switch self {
        case .root, .apps: "/"
        case .media(let inner), .app(_, let inner): inner
        }
    }

    /// The app whose container this is, or nil for Media.
    var service: String? {
        if case .app(let name, _) = self { name } else { nil }
    }

    /// The virtual path, ending in a slash.
    var path: String {
        switch self {
        case .root: "/"
        case .apps: "/Apps/"
        case .media(let inner): "/Media" + (inner == "/" ? "/" : inner + "/")
        case .app(let name, let inner): "/Apps/\(name)" + inner.dropFirst("/Documents".count) + "/"
        }
    }

    func child(_ name: String) -> Place {
        switch self {
        case .media(let inner): .media((inner == "/" ? "" : inner) + "/" + name)
        case .app(let app, let inner): .app(app, inner + "/" + name)
        default: self
        }
    }
}

/// The connections to one phone, kept on a queue of their own because every call blocks.
private actor Link {
    private let udid: String
    private let queue = DispatchSerialQueue(label: "sesh.phone")
    private var media: AFC?
    private var containers: [String: AFC] = [:]
    private var bundles: [String: String] = [:]

    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    init(_ udid: String) { self.udid = udid }

    /// Runs `body`, starting over once with fresh connections if the old ones broke.
    func run<T>(_ body: (isolated Link) throws -> T) throws -> T {
        do {
            return try body(self)
        } catch PhoneError.wire {
            reset()
            return try body(self)
        } catch let error as PhoneError {
            reset()
            throw error
        }
    }

    func afc(_ place: Place) throws -> (AFC, String) {
        switch place {
        case .media(let inner):
            if media == nil { media = try session().media() }
            return (media!, inner)
        case .app(let name, let inner):
            if bundles[name] == nil { _ = try appNames() }
            guard let bundle = bundles[name] else { throw FileFailure("\(name) no longer shares its files.") }
            if containers[bundle] == nil { containers[bundle] = try session().documents(bundle) }
            return (containers[bundle]!, inner)
        default:
            throw FileFailure("\(place.path) only holds folders.")
        }
    }

    /// The apps that share files, by display name, with a bundle ID added where two share a name.
    func appNames() throws -> [String] {
        let apps = try session().sharingApps().compactMap { app -> (String, String)? in
            guard let id = app["CFBundleIdentifier"] as? String else { return nil }
            return ((app["CFBundleDisplayName"] as? String) ?? (app["CFBundleName"] as? String) ?? id, id)
        }
        let counts = Dictionary(apps.map { ($0.0, 1) }, uniquingKeysWith: +)
        bundles = Dictionary(apps.map { counts[$0.0]! > 1 ? ("\($0.0) (\($0.1))", $0.1) : $0 }) { a, _ in a }
        return bundles.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Copies a file or folder, a file a chunk at a time.
    func copy(_ from: Place, _ to: Place) throws {
        let (source, path) = try afc(from)
        let (target, destination) = try afc(to)
        if try source.info(path).folder {
            try target.makeFolder(destination)
            for name in try source.list(path) { try copy(from.child(name), to.child(name)) }
            return
        }
        let reading = try source.open(path, .read)
        defer { try? source.close(reading) }
        let writing = try target.open(destination, .write)
        defer { try? target.close(writing) }
        while true {
            try Task.checkCancellation()
            let chunk = try source.read(reading, AFC.chunk)
            if chunk.isEmpty { break }
            try target.write(writing, chunk)
        }
    }

    private func session() throws -> Lockdown {
        let lockdown = try Lockdown(udid)
        try lockdown.startSession()
        return lockdown
    }

    private func reset() {
        media = nil
        containers = [:]
    }
}
