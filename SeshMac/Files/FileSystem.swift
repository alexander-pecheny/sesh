import Foundation

/// One file or folder a Side lists.
struct FileEntry: Hashable, Sendable {
    var name: String
    var folder: Bool
    var size: Int64?
    var modified: Date?
}

struct FileFailure: LocalizedError, Sendable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// The files of one Machine, as a Side and a Transfer use them. A folder's path ends in a slash,
/// and every path is absolute as the Machine spells it.
@MainActor
protocol FileSystem: AnyObject {
    /// The folder a new Side opens in.
    func start() async throws -> String
    /// A folder's entries, and the folder as the Machine names it, so that `..` can climb past it.
    func list(_ folder: String) async throws -> (folder: String, entries: [FileEntry])
    /// Copies a file to a local one, reporting the bytes read so far.
    func read(_ path: String, into local: URL, progress: @escaping (Int64) -> Void) async throws
    /// Copies a local file to `path`, replacing anything there, reporting the bytes written so far.
    func write(_ local: URL, to path: String, progress: @escaping (Int64) -> Void) async throws
    func makeFolder(_ path: String) async throws
    /// Moves or renames a file or folder within this Machine.
    func move(_ path: String, to target: String) async throws
    /// Copies a file or folder within this Machine.
    func copy(_ path: String, to target: String) async throws
    /// Removes files and folders, folders with everything in them.
    func delete(_ paths: [String]) async throws
    func exists(_ path: String) async -> Bool
    /// Whether the user may change what is at or under `path`.
    func writable(_ path: String) -> Bool
}

extension FileSystem {
    func writable(_ path: String) -> Bool { true }
}
