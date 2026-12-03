import Foundation

/// Paths as Sides spell them, a folder's ending in a slash.
enum FilePaths {
    /// A path without the slash that marks a folder, as commands and FileManager take it.
    static func bare(_ path: String) -> String { path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path }

    static func name(_ path: String) -> String { (bare(path) as NSString).lastPathComponent }

    static func parent(_ path: String) -> String {
        let up = (bare(path) as NSString).deletingLastPathComponent
        return up.hasSuffix("/") ? up : up + "/"
    }

    static func join(_ folder: String, _ name: String) -> String { (folder.hasSuffix("/") ? folder : folder + "/") + name }

    /// `name`, or the first of "name 2", "name 3" and so on that is not taken.
    static func free(_ name: String, taken: Set<String>) -> String {
        guard taken.contains(name) else { return name }
        let ext = (name as NSString).pathExtension
        let stem = ext.isEmpty || name.hasPrefix(".") && !name.dropFirst().contains(".") ? name : (name as NSString).deletingPathExtension
        let tail = stem == name ? "" : "." + ext
        var number = 2
        while taken.contains("\(stem) \(number)\(tail)") { number += 1 }
        return "\(stem) \(number)\(tail)"
    }
}
