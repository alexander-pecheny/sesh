import AppKit

/// The Mac's own files, through FileManager.
final class MacFiles: FileSystem {
    static let shared = MacFiles()
    private let manager = FileManager.default

    func start() async throws -> String { manager.homeDirectoryForCurrentUser.path + "/" }

    func list(_ folder: String) async throws -> (folder: String, entries: [FileEntry]) {
        let url = URL(filePath: folder, directoryHint: .isDirectory).standardizedFileURL
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        let found = try await Task.detached {
            try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys)
        }.value
        let entries = found.map { item in
            let values = try? item.resourceValues(forKeys: Set(keys))
            return FileEntry(name: item.lastPathComponent, folder: values?.isDirectory ?? false,
                             size: values?.fileSize.map(Int64.init), modified: values?.contentModificationDate)
        }
        let path = url.path
        return (path.hasSuffix("/") ? path : path + "/", entries)
    }

    func read(_ path: String, into local: URL, progress: @escaping (Int64) -> Void) async throws {
        try await copyFile(URL(filePath: path), to: local, progress: progress)
    }

    func write(_ local: URL, to path: String, progress: @escaping (Int64) -> Void) async throws {
        try await copyFile(local, to: URL(filePath: path), progress: progress)
    }

    func makeFolder(_ path: String) async throws {
        try manager.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    func move(_ path: String, to target: String) async throws {
        let (from, to) = (FilePaths.bare(path), FilePaths.bare(target))
        try await Task.detached { try FileManager.default.moveItem(atPath: from, toPath: to) }.value
    }

    func copy(_ path: String, to target: String) async throws {
        let (from, to) = (FilePaths.bare(path), FilePaths.bare(target))
        try await Task.detached { try FileManager.default.copyItem(atPath: from, toPath: to) }.value
    }

    /// The Mac's deletions go to the Trash, where the user can take them back.
    func delete(_ paths: [String]) async throws {
        for path in paths { try manager.trashItem(at: URL(filePath: FilePaths.bare(path)), resultingItemURL: nil) }
    }

    func exists(_ path: String) async -> Bool { manager.fileExists(atPath: FilePaths.bare(path)) }

    /// Copies in chunks off the main thread, replacing what is at `target`.
    private func copyFile(_ source: URL, to target: URL, progress: @escaping (Int64) -> Void) async throws {
        let report: @Sendable (Int64) -> Void = { done in Task { @MainActor in progress(done) } }
        try await Task.detached {
            let input = try FileHandle(forReadingFrom: source)
            defer { try? input.close() }
            FileManager.default.createFile(atPath: target.path, contents: nil)
            let output = try FileHandle(forWritingTo: target)
            defer { try? output.close() }
            var done: Int64 = 0
            while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
                try Task.checkCancellation()
                try output.write(contentsOf: chunk)
                done += Int64(chunk.count)
                report(done)
            }
        }.value
    }
}

/// A Host's files, through shell commands and SFTP on its Link.
final class HostFiles: FileSystem {
    let machine: Machine

    init(_ machine: Machine) { self.machine = machine }

    func start() async throws -> String {
        let home = try await run("printf %s \"$HOME\"")
        return home.hasSuffix("/") ? home : home + "/"
    }

    /// GNU find names each entry's type, size and time in one pass; a BSD Host falls back to stat.
    func list(_ folder: String) async throws -> (folder: String, entries: [FileEntry]) {
        let gnu = "find . -mindepth 1 -maxdepth 1 -printf '%Y\\t%s\\t%T@\\t%P\\n' 2>/dev/null"
        let bsd = "t=$(printf '\\t'); ls -A | while IFS= read -r f; do "
            + "stat -L -f \"%HT$t%z$t%m$t%N\" \"$f\" 2>/dev/null || printf 'l\\t0\\t0\\t%s\\n' \"$f\"; done"
        let out = try await run("cd -- \(shellPath(folder)) && pwd && { \(gnu) || { \(bsd); }; }")
        var lines = out.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let here = lines.isEmpty ? folder : lines.removeFirst()
        let entries = lines.compactMap { line -> FileEntry? in
            let parts = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false)
            guard parts.count == 4, !parts[3].isEmpty else { return nil }
            let kind = String(parts[0])
            return FileEntry(name: String(parts[3]), folder: kind == "d" || kind == "Directory",
                             size: Int64(parts[1]), modified: Double(parts[2]).map(Date.init(timeIntervalSince1970:)))
        }
        return (here.hasSuffix("/") ? here : here + "/", entries)
    }

    /// SFTP says nothing as it goes, so progress is the local file growing.
    func read(_ path: String, into local: URL, progress: @escaping (Int64) -> Void) async throws {
        guard let link = machine.link else { throw FileFailure("\(machine.title) has no connection.") }
        let watch = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                if let size = try? FileManager.default.attributesOfItem(atPath: local.path)[.size] as? Int64 { progress(size) }
            }
        }
        defer { watch.cancel() }
        let ran = await link.get(path, into: local)
        guard ran.ok else { throw FileFailure("\(FilePaths.name(path)) could not be read from \(machine.title): \(ran.problem)") }
    }

    func write(_ local: URL, to path: String, progress: @escaping (Int64) -> Void) async throws {
        guard let link = machine.link else { throw FileFailure("\(machine.title) has no connection.") }
        let ran = await link.put(file: local, to: path)
        guard ran.ok else { throw FileFailure("\(FilePaths.name(path)) could not be written to \(machine.title): \(ran.problem)") }
        progress((try? FileManager.default.attributesOfItem(atPath: local.path)[.size] as? Int64) ?? 0)
    }

    func makeFolder(_ path: String) async throws { _ = try await run("mkdir -p -- \(shellPath(path))") }

    func move(_ path: String, to target: String) async throws {
        _ = try await run("mv -- \(shellPath(FilePaths.bare(path))) \(shellPath(FilePaths.bare(target)))")
    }

    func copy(_ path: String, to target: String) async throws {
        _ = try await run("cp -R -- \(shellPath(FilePaths.bare(path))) \(shellPath(FilePaths.bare(target)))")
    }

    func delete(_ paths: [String]) async throws {
        _ = try await run("rm -rf -- " + paths.map { shellPath(FilePaths.bare($0)) }.joined(separator: " "))
    }

    func exists(_ path: String) async -> Bool {
        let file = shellPath(FilePaths.bare(path))
        return await machine.run("[ -e \(file) ] || [ -L \(file) ]").ok
    }

    private func run(_ command: String) async throws -> String {
        let ran = await machine.run(command)
        guard ran.ok else { throw FileFailure(ran.problem.isEmpty ? "\(machine.title) could not do that." : ran.problem) }
        return ran.out
    }
}
