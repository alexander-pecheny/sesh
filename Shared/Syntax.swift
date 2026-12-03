import Foundation

/// Which tree-sitter grammar colours a file, from its name, its extension or its first line.
enum Syntax {
    /// Every language the Mac's code editor colours, as the language menu lists them.
    static let titles: [(name: String, title: String)] = [
        ("bash", "Shell"), ("c", "C"), ("cpp", "C++"), ("css", "CSS"), ("dockerfile", "Dockerfile"), ("go", "Go"),
        ("html", "HTML"), ("javascript", "JavaScript"), ("json", "JSON"), ("markdown", "Markdown"), ("python", "Python"),
        ("rust", "Rust"), ("swift", "Swift"), ("toml", "TOML"), ("tsx", "TSX"), ("typescript", "TypeScript"), ("yaml", "YAML"),
    ]

    private static let extensions: [String: String] = [
        "rs": "rust", "py": "python", "pyi": "python", "swift": "swift",
        "js": "javascript", "mjs": "javascript", "cjs": "javascript", "jsx": "javascript",
        "ts": "typescript", "mts": "typescript", "cts": "typescript", "tsx": "tsx", "go": "go",
        "c": "c", "h": "c", "cc": "cpp", "cpp": "cpp", "cxx": "cpp", "hpp": "cpp", "hh": "cpp", "hxx": "cpp",
        "sh": "bash", "bash": "bash", "zsh": "bash", "toml": "toml", "yaml": "yaml", "yml": "yaml",
        "json": "json", "jsonc": "json", "md": "markdown", "markdown": "markdown", "html": "html", "htm": "html",
        "css": "css", "dockerfile": "dockerfile",
    ]

    private static let names: [String: String] = [
        "dockerfile": "dockerfile", "containerfile": "dockerfile", ".bashrc": "bash", ".zshrc": "bash", ".profile": "bash",
        ".bash_profile": "bash", ".zprofile": "bash", ".zshenv": "bash", "pkgbuild": "bash", "cargo.lock": "toml",
        ".clang-format": "yaml",
    ]

    /// The programs a shebang names, by the grammar of what they run.
    private static let interpreters: [(String, String)] = [
        ("python", "python"), ("node", "javascript"), ("deno", "typescript"), ("bun", "typescript"), ("ts-node", "typescript"),
        ("swift", "swift"), ("bash", "bash"), ("zsh", "bash"), ("sh", "bash"),
    ]

    static func language(of path: String, firstLine: String?) -> String? {
        let name = (path as NSString).lastPathComponent.lowercased()
        if let known = names[name] { return known }
        if let known = extensions[(name as NSString).pathExtension] { return known }
        guard let line = firstLine, line.hasPrefix("#!") else { return nil }
        let words = line.dropFirst(2).split(separator: " ").map { ($0 as NSString).lastPathComponent }
        let program = words.first == "env" ? words.dropFirst().first { !$0.hasPrefix("-") } : words.first
        guard let program else { return nil }
        return interpreters.first { program.hasPrefix($0.0) }?.1
    }
}
