import Foundation

/// Finds a file the Agent named only by itself, such as `transcript.txt`, by trying the folders
/// the conversation named on the machine.
enum Probe {
    /// Every folder named in `texts`, the last named first. A path may hold spaces, so each run of
    /// text from a `/` to the end of its line or quote gives every folder along it, and itself.
    static func folders(in texts: [String], limit: Int = 100) -> [String] {
        var found: [String] = []
        for text in texts.reversed() {
            for match in text.matches(of: #/~?\/[^\n\x22\x27`<>|;&()]*/#).reversed() {
                if match.range.lowerBound > text.startIndex {
                    let before = text[text.index(before: match.range.lowerBound)]
                    guard before.isWhitespace || "\"'`([<=:".contains(before) else { continue }
                }
                let run = match.output.trimmingCharacters(in: .whitespaces.union(.punctuationCharacters.subtracting(["/", "~"])))
                var along = [run.hasSuffix("/") ? run : run + "/"]
                var end = run.endIndex
                while let slash = run[..<end].lastIndex(of: "/") {
                    along.append(String(run[...slash]))
                    end = slash
                }
                for folder in along where folder.count > 1 && !found.contains(folder) { found.append(folder) }
            }
        }
        // A copy kept in a scratch folder is the Agent's working file, not the one it means.
        let scratch = { (folder: String) in ["/tmp/", "/private/tmp/", "/var/folders/", "/private/var/folders/"].contains { folder.hasPrefix($0) } }
        return Array((found.filter { !scratch($0) } + found.filter(scratch)).prefix(limit))
    }

    /// A command that prints the first of `paths` that is a file on the machine.
    static func command(_ paths: [String]) -> String {
        paths.map { "[ -f \(shellPath($0)) ] && printf %s \(quote($0)) && exit" }.joined(separator: "; ")
    }
}
