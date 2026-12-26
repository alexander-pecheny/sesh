/// What a drop does with the files it carries, decided as Finder decides it.
struct FileDrop: Equatable {
    var paths: [String]
    var move: Bool

    /// Moves on the same disk and copies elsewhere; Option copies and Command moves. A folder never
    /// goes into itself, and nothing moves to where it already is. `near` is whether the target is on
    /// the same disk, and `movable` whether the files may leave where they are.
    static func plan(_ paths: [String], into folder: String, sameMachine: Bool, near: Bool, movable: Bool,
                     option: Bool, command: Bool) -> FileDrop? {
        guard !(option && command), !sameMachine || !paths.contains(where: { $0.hasSuffix("/") && folder.hasPrefix($0) }) else { return nil }
        guard command || near && movable && !option else { return paths.isEmpty ? nil : FileDrop(paths: paths, move: false) }
        let away = sameMachine ? paths.filter { FilePaths.parent($0) != folder } : paths
        return movable && !away.isEmpty ? FileDrop(paths: away, move: true) : nil
    }
}
