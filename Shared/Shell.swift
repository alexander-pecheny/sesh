import Foundation

/// A coding agent Sesh can start and show, as its agent file describes it. Claude's, Codex's
/// and pi's come with Sesh; a machine's helper names any others it knows, and Sesh remembers
/// them. Anything else sesh-mux finds stays hidden.
struct Agent: Hashable, Identifiable, Decodable {
    let rawValue: String
    let title: String
    let install: String?
    /// Shell lines that print `out <name>` when the Agent is not logged in, and how to log in.
    let loggedIn: String?
    let login: String?
    /// Whether Sesh can read and switch the Agent's models on its model menu.
    let switchesModels: Bool
    private let start: Start
    private let resume: [String]
    private let idLength: Int?

    private struct Start: Decodable {
        var new: [String]?
        var remote: [String]?
        var bypass: [String]?
    }

    private struct Resume: Decodable { let args: [String]? }
    private struct Files: Decodable { let id_length: Int? }

    private enum Keys: String, CodingKey {
        case name, title, install, logged_in, login, start, resume, transcript, models
    }

    init(from decoder: Decoder) throws {
        let file = try decoder.container(keyedBy: Keys.self)
        rawValue = try file.decode(String.self, forKey: .name)
        title = try file.decodeIfPresent(String.self, forKey: .title) ?? rawValue
        install = try file.decodeIfPresent(String.self, forKey: .install)
        loggedIn = try file.decodeIfPresent(String.self, forKey: .logged_in)
        login = try file.decodeIfPresent(String.self, forKey: .login)
        switchesModels = file.contains(.models)
        start = try file.decodeIfPresent(Start.self, forKey: .start) ?? Start()
        resume = try file.decodeIfPresent(Resume.self, forKey: .resume)?.args ?? []
        idLength = try file.decodeIfPresent(Files.self, forKey: .transcript)?.id_length
    }

    static func == (one: Agent, other: Agent) -> Bool { one.rawValue == other.rawValue }
    func hash(into hasher: inout Hasher) { hasher.combine(rawValue) }

    var id: String { rawValue }
    /// An Agent that never asks permission has no mode to choose.
    var asks: Bool { !(start.bypass ?? []).isEmpty }

    static let claude = builtIn("claude")
    static let codex = builtIn("codex")
    static let pi = builtIn("pi")

    /// With `bypass` the Agent asks no permission; without it, the chat shows each question. With a
    /// Transcript, the Agent picks up the conversation it holds.
    func args(_ name: String, resuming transcript: String? = nil, remote: Bool = true, bypass: Bool = true) -> [String] {
        let stem = ((transcript ?? "") as NSString).lastPathComponent.replacingOccurrences(of: ".jsonl", with: "")
        let id = idLength.map { String(stem.suffix($0)) } ?? stem
        let session = transcript == nil ? start.new ?? [] : resume
        let args = (remote ? start.remote ?? [] : []) + (bypass ? start.bypass ?? [] : []) + session
        // A new Claude gets its session id from Sesh, so sesh-mux knows its Transcript before any hook runs.
        let uuid = UUID().uuidString.lowercased()
        return args.map {
            $0.replacingOccurrences(of: "{id}", with: id).replacingOccurrences(of: "{path}", with: transcript ?? "")
                .replacingOccurrences(of: "{name}", with: name).replacingOccurrences(of: "{uuid}", with: uuid)
        }
    }

    init?(rawValue: String) {
        guard let known = Self.known.first(where: { $0.rawValue == rawValue }) else { return nil }
        self = known
    }

    /// Every Agent Sesh knows: the built-in ones, then those machines named.
    static var allCases: [Agent] { known }

    /// The test bundle carries its own copy, since it has no app around it.
    private static let builtIns: [Agent] = ([Bundle.main] + Bundle.allBundles).lazy
        .compactMap { $0.url(forResource: "agents", withExtension: "json") }.first
        .flatMap { try? Data(contentsOf: $0) }
        .flatMap { try? JSONDecoder().decode([Agent].self, from: $0) } ?? []

    private static func builtIn(_ name: String) -> Agent {
        guard let agent = builtIns.first(where: { $0.rawValue == name }) else { fatalError("agents.json lacks \(name)") }
        return agent
    }

    private static let remembered = "agents"
    private static var learnt: [Agent] = UserDefaults.standard.data(forKey: remembered)
        .flatMap { try? JSONDecoder().decode([Agent].self, from: $0) } ?? []

    private static var known: [Agent] {
        builtIns + learnt.filter { agent in !builtIns.contains(agent) }
    }

    /// Learns the Agents a machine's helper knows, which a helper too old to tell leaves as they were.
    /// Each agent file is kept whole, so what Sesh remembers decodes as the helper wrote it.
    @MainActor
    static func learn(on runner: Runner) async {
        let ran = await runner.run("\(Helper.path) agents")
        typealias File = [String: Any]
        guard ran.ok, let listed = (try? JSONSerialization.jsonObject(with: Data(ran.out.utf8))) as? File,
              let named = listed["agents"] as? [File] else { return }
        let kept = UserDefaults.standard.data(forKey: remembered).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [File] ?? []
        let added = named.filter { file in !builtIns.contains { $0.rawValue == file["name"] as? String } }
        let names = Set(added.compactMap { $0["name"] as? String })
        let files = kept.filter { !names.contains($0["name"] as? String ?? "") } + added
        guard let data = try? JSONSerialization.data(withJSONObject: files),
              let agents = try? JSONDecoder().decode([Agent].self, from: data) else { return }
        UserDefaults.standard.set(data, forKey: remembered)
        learnt = agents
    }
}

/// Where Sesh's transcript helper lives on every machine (ADR 0006).
enum Helper {
    /// The published helpers this build trusts: their version, release and SHA-256 by platform.
    struct Published: Decodable {
        let version: String
        let url: String
        let sha256: [String: String]
        /// When it was built, which orders sesh-mux builds; missing from older pins.
        var build: UInt64?
    }
    static let published = pinned("helpers")

    #if os(macOS)
    /// `-helpers DIR` points at `build/helpers`, so a helper not yet released can be tried.
    static let local = UserDefaults.standard.string(forKey: "helpers").map { URL(filePath: $0) }
    #else
    static let local: URL? = nil
    #endif

    /// The helper this build runs, as its `--version` prints it.
    static let version: String? = local.map {
        (try? String(contentsOf: $0.appending(path: "version"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    } ?? published?.version

    /// The follower a helper runs and the Session log it keeps, as in `p4-s1`, which every build
    /// that names the same pair shares (ADR 0014); a helper from before is known by its version.
    static func follower(of version: String?) -> String? {
        version?.split(separator: "+").last?.split(separator: ".").dropFirst().first.map(String.init) ?? version
    }
    static let follower = follower(of: version)

    /// Named for its version, so builds that pin different helpers share a machine without
    /// replacing each other's.
    static let file = "sesh-transcript-" + (version?.split(separator: "+").last.map(String.init) ?? "unpinned")
    static let path = "~/.sesh/bin/\(file)"
    static let unpack = unpack(file)
    /// `sesh search` on the machine's PATH, through a name that outlives each helper version;
    /// a `sesh` the user put in ~/.local/bin themselves stays.
    static let link = "ln -sfn \(file) ~/.sesh/bin/sesh && mkdir -p ~/.local/bin"
        + " && { [ ! -e ~/.local/bin/sesh ] || [ -L ~/.local/bin/sesh ]; } && ln -sfn ~/.sesh/bin/sesh ~/.local/bin/sesh"

    /// rmosh's mosh-server, which the Mac's Terminals start on the Host. It is GPL, so it ships
    /// beside the helper rather than inside it, pinned by the rmosh commit it was built from.
    static let mosh = pinned("mosh-server")
    static let moshFile = version(local: "mosh-version", pinned: mosh).map { "mosh-server-\($0)" }
    static let moshServer = moshFile.map { "~/.sesh/bin/\($0)" }

    /// sesh-mux, the terminal server Tasks run in, pinned by the commit it was built from.
    static let mux = pinned("sesh-mux")
    static let muxVersion = version(local: "mux-version", pinned: mux)
    static let muxBuild = local == nil ? mux?.build : version(local: "mux-build", pinned: nil).flatMap { UInt64($0) }

    private static func pinned(_ resource: String) -> Published? {
        Bundle.main.url(forResource: resource, withExtension: "json")
            .flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode(Published.self, from: $0) }
    }

    private static func version(local file: String, pinned: Published?) -> String? {
        local.flatMap {
            (try? String(contentsOf: $0.appending(path: file), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        } ?? pinned?.version
    }

    /// The build's name for what `uname -sm` printed, as in `linux-x86_64`.
    static func name(_ platform: String) -> String { platform.lowercased().replacingOccurrences(of: " ", with: "-") }

    /// Unpacked beside its place and moved in whole, so a command racing it never runs half a file.
    static func unpack(_ file: String) -> String {
        let bin = "$HOME/.sesh/bin"
        return "gunzip -c \(bin)/\(file).gz > \(bin)/\(file).part && chmod 755 \(bin)/\(file).part"
            + " && mv -f \(bin)/\(file).part \(bin)/\(file) && rm -f \(bin)/\(file).gz"
    }

    /// Fetches the pinned build onto the machine and installs it only if its hash matches.
    static func download(_ name: String) -> String? {
        published.flatMap { download("sesh-transcript", as: file, from: $0, for: name) }
    }

    static func download(_ program: String, as file: String, from published: Published, for name: String) -> String? {
        guard let sha = published.sha256[name] else { return nil }
        let gz = "$HOME/.sesh/bin/\(file).gz"
        let url = quote(published.url + "\(program)-\(name).gz")
        let check = "echo '\(sha)  '\(gz) | { sha256sum -c - || shasum -a 256 -c -; } >/dev/null 2>&1"
        // A stalled download would hold up every Conversation on the machine, so it gives up
        // and the device fetches the helper instead.
        let fetch = "curl -fsSL --connect-timeout 10 --max-time 60 \(url) -o \(gz) || wget -qT 30 -t 1 -O \(gz) \(url)"
        return "mkdir -p ~/.sesh/bin && { \(fetch); } && \(check) && \(unpack(file))"
    }
}

/// What one shell command left behind.
struct Ran {
    let status: Int32
    let out: String
    let err: String
    var ok: Bool { status == 0 }
    /// The Host stopped answering, as it does to a Mac that sleeps: a mosh pipe says 255, and a
    /// Link whose connection or channel died says -1.
    var lost: Bool { status == 255 || status < 0 }

    /// sesh-mux prints its errors as JSON on stderr; anything else is shown as it came.
    var problem: String {
        let mux = err.split(separator: "\n").lazy
            .compactMap { try? JSONDecoder().decode(MuxError.self, from: Data($0.utf8)) }.last
        let text = mux?.error.message ?? err.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "the command failed with status \(status)" : text
    }
}

struct MuxError: Decodable {
    struct Detail: Decodable { let message: String }
    let error: Detail
}

/// A machine Sesh runs shell commands on: a Host over SSH, or the Mac itself.
@MainActor
protocol Runner: AnyObject {
    var title: String { get }
    func run(_ command: String) async -> Ran
    /// Runs `command` until it exits or the calling task is cancelled, handing each line of
    /// its stdout to `line` as it arrives.
    func stream(_ command: String, line: @escaping (String) -> Void) async -> Ran
    /// As `stream`, but over ssh even where mosh carries streams: a mosh pipe sends only so
    /// much ahead of its acknowledgements, which slows a download to a crawl.
    func fetch(_ command: String, line: @escaping (String) -> Void) async -> Ran
    /// Whether a stream can be written to, which the phone's can only over a mosh pipe.
    var talks: Bool { get }
    /// As `stream`, handing `opened` a way to write lines to the command's stdin once it runs.
    func stream(_ command: String, opened: @escaping (@escaping (String) -> Void) -> Void, line: @escaping (String) -> Void) async -> Ran
    /// Writes `data` to `path` on the machine, relative to its home folder unless absolute.
    func put(_ data: Data, to path: String) async -> Ran
    /// Puts the pinned helper in place and sesh-mux's server up, once a run, as every use of a
    /// machine asks first.
    func prepare() async -> String?
    var follower: FollowerLink { get }
    /// What streams from the machine travel over, as "mosh" or "ssh"; nil on this device itself.
    var carrier: String? { get }

    /// Saves a pasted image on the machine and returns its absolute path there.
    func upload(_ data: Data, ext: String, progress: @escaping (Double) -> Void) async -> String?
    /// The link that opens the Claude app on the Agent in `pane`.
    func claudeLink(for pane: String) async -> URL?
    #if os(iOS)
    /// The Link photo Uploads go over.
    var uploads: HostLink? { get }
    #endif
}

extension Runner {
    var carrier: String? { nil }
    var talks: Bool { false }
    func stream(_ command: String, opened: @escaping (@escaping (String) -> Void) -> Void, line: @escaping (String) -> Void) async -> Ran {
        await stream(command, line: line)
    }
    func fetch(_ command: String, line: @escaping (String) -> Void) async -> Ran { await stream(command, line: line) }
    func upload(_ data: Data, ext: String, progress: @escaping (Double) -> Void) async -> String? { nil }
    func claudeLink(for pane: String) async -> URL? { nil }

    func read(_ path: String) async -> Data? {
        Data(base64Encoded: await run("base64 < \(shellPath(path)) | tr -d '\\n'").out)
    }
}

/// Whole lines out of the chunks a stream arrives in.
struct LineSplitter {
    private var buffer = Data()

    mutating func feed(_ chunk: Data) -> [String] {
        buffer.append(chunk)
        var lines: [String] = []
        while let end = buffer.firstIndex(of: UInt8(ascii: "\n")) {
            lines.append(String(decoding: buffer[buffer.startIndex..<end], as: UTF8.self))
            buffer.removeSubrange(buffer.startIndex...end)
        }
        return lines
    }

    /// What is left after the last newline, once the stream has ended.
    mutating func flush() -> String? {
        defer { buffer.removeAll() }
        return buffer.isEmpty ? nil : String(decoding: buffer, as: UTF8.self)
    }
}

/// `path` quoted for the shell, with a leading `~/` still meaning the home folder.
func shellPath(_ path: String) -> String {
    path.hasPrefix("~/") ? "\"$HOME\"/" + quote(String(path.dropFirst(2))) : quote(path)
}

func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }

/// `command` run until the app's end of its stdin closes, which happens however the app ends, so
/// no command the Mac streams outlives the app that reads it. sh gives a background job
/// /dev/null for stdin, so the watcher reads the real one through fd 3.
func tethered(_ command: String) -> String {
    "exec 3<&0; { \(command)\n} 3<&- & child=$!; { cat <&3 >/dev/null; kill $child 2>/dev/null; } >/dev/null 2>&1 & wait $child"
}

enum Names {
    /// A name sesh-mux accepts as an agent name and git as a branch.
    static func slug(_ text: String) -> String {
        var slug = ""
        let latin = text.applyingTransform(.toLatin, reverse: false)?.applyingTransform(.stripDiacritics, reverse: false) ?? text
        for character in latin.lowercased() {
            let keep = character.isASCII && (character.isLetter || character.isNumber || character == "_")
            if keep { slug.append(character) } else if !slug.isEmpty, slug.last != "-" { slug.append("-") }
        }
        while slug.last == "-" { slug.removeLast() }
        if let first = slug.first, !first.isLetter { slug = "c-" + slug }
        return String(slug.prefix(32))
    }

    /// The folder sesh-mux gives a Worktree of `branch`: unlike a slug, it keeps the whole name, so
    /// `fix-2` and `fix-3` never share one.
    static func folder(_ branch: String) -> String {
        let folder = branch.lowercased().split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.joined(separator: "-")
        return folder.isEmpty ? "worktree" : folder
    }

    /// `name`, or `name-2`, `name-3` and so on when another Agent already goes by it.
    static func free(_ name: String, taken: Set<String>) -> String {
        var free = name, n = 1
        while taken.contains(free) {
            n += 1
            free = slug(name.prefix(32 - "-\(n)".count) + "-\(n)")
        }
        return free
    }
}
