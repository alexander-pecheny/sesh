import XCTest

/// A machine that plays each stream from a script, then holds the last one open until it is
/// cancelled, and answers every command with `answer`.
@MainActor
private final class Scripted: Runner {
    let title = "test"
    var scripts: [(lines: [String], status: Int32)]
    var answer = Ran(status: 0, out: "", err: "")
    private(set) var commands: [String] = []
    private(set) var streams = 0
    var talks = false
    var online = true
    private(set) var written: [String] = []
    /// Sends a line down the stream held open.
    private(set) var say: (String) -> Void = { _ in }
    private(set) lazy var follower = FollowerLink(self, pause: .milliseconds(1), online: { [unowned self] in online })

    init(_ scripts: [(lines: [String], status: Int32)]) { self.scripts = scripts }

    func run(_ command: String) async -> Ran {
        commands.append(command)
        return answer
    }

    func stream(_ command: String, line: @escaping (String) -> Void) async -> Ran {
        commands.append(command)
        streams += 1
        say = line
        guard !scripts.isEmpty else {
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) }
            return Ran(status: -1, out: "", err: "cancelled")
        }
        let script = scripts.removeFirst()
        script.lines.forEach(line)
        return Ran(status: script.status, out: "", err: script.status > 0 ? "it broke" : "")
    }

    func stream(_ command: String, opened: @escaping (@escaping (String) -> Void) -> Void, line: @escaping (String) -> Void) async -> Ran {
        opened { [weak self] in self?.written.append($0) }
        return await stream(command, line: line)
    }

    func put(_ data: Data, to path: String) async -> Ran { answer }
    func prepare() async -> String? { nil }
}

@MainActor
final class FollowerLinkTests: XCTestCase {
    private let hello = #"{"protocol":5,"t":"hello","version":"test"}"#

    private func item(seq: Int) -> String { #"{"t":"item","session":"w1:p1","id":"a","seq":\#(seq)}"# }

    /// Runs `body` until `machine` has opened `streams` streams, then cancels it.
    private func run(_ machine: Scripted, until streams: Int, _ body: @escaping () async -> Void) async {
        let task = Task { await body() }
        for _ in 0..<2000 where machine.streams < streams { try? await Task.sleep(for: .milliseconds(1)) }
        task.cancel()
        await task.value
        XCTAssertGreaterThanOrEqual(machine.streams, streams)
    }

    func testAWatchComesBackAfterADropFromTheLastItemHeld() async {
        let machine = Scripted([([hello, item(seq: 7)], -1)])
        var seq = 0, lines: [String] = []
        await run(machine, until: 2) {
            await machine.follower.watch("w1:p1", from: { seq }, line: { line in
                lines.append(line)
                if line.contains(#""seq":7"#) { seq = 7 }
            }, problem: { XCTFail($0) })
        }
        XCTAssertEqual(lines, [hello, item(seq: 7)])
        XCTAssertTrue(machine.commands[0].hasSuffix("attach --watch 'w1:p1'"), machine.commands[0])
        XCTAssertTrue(machine.commands[1].hasSuffix("attach --watch 'w1:p1:7'"), machine.commands[1])
    }

    /// Where a stream can be written to, one carries every watch, each line reaches only its
    /// session, and a drop asks for each again from the last item held.
    func testOneStreamCarriesEveryWatch() async {
        let p2 = #"{"t":"item","session":"w1:p2","id":"b","seq":8}"#
        let machine = Scripted([([hello, item(seq: 7), p2], -1)])
        machine.talks = true
        var one: [String] = [], two: [String] = [], seq = 0
        let watching = [
            Task { await machine.follower.watch("w1:p1", from: { seq }, line: { one.append($0); if $0.contains(#""seq":7"#) { seq = 7 } }, problem: { XCTFail($0) }) },
            Task { await machine.follower.watch("w1:p2", from: { 0 }, line: { two.append($0) }, problem: { XCTFail($0) }) },
        ]
        for _ in 0..<2000 where machine.streams < 2 { try? await Task.sleep(for: .milliseconds(1)) }
        watching.forEach { $0.cancel() }
        for task in watching { await task.value }
        XCTAssertEqual(one, [hello, item(seq: 7)])
        XCTAssertEqual(two, [hello, p2])
        XCTAssertTrue(machine.commands.allSatisfy { $0.hasSuffix("attach --sessions") }, "\(machine.commands)")
        XCTAssertTrue(machine.written.contains { $0.contains("w1:p1") && $0.contains("\"since\":7") }, "\(machine.written)")
        XCTAssertTrue(machine.written.contains { $0.contains("unwatch") && $0.contains("w1:p2") }, "\(machine.written)")
    }

    /// The session on screen is asked for with the stream itself and the rest wait for it. They
    /// then take turns, each its newest items before any gets more; one that comes on screen
    /// between its turns gets all it lacks at once.
    func testTheSessionOnScreenCatchesUpFirstAndTheRestTakeTurns() async {
        let machine = Scripted([])
        machine.talks = true
        let sessions = (1...6).map { "w1:p\($0)" }
        var shown = "w1:p6"
        let watching = sessions.map { session in
            Task { await machine.follower.watch(session, from: { 0 }, onScreen: { shown == session }, line: { _ in }, problem: { XCTFail($0) }) }
        }
        for _ in 0..<1000 where machine.streams < 1 { try? await Task.sleep(for: .milliseconds(1)) }
        /// What was asked since the last look, as "watch p1".
        var looked = 0
        func asked() -> [String] {
            defer { looked = machine.written.count }
            return machine.written[looked...].compactMap { text in
                let request = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
                guard let op = request?["op"] as? String, let session = request?["session"] as? String else { return nil }
                return "\(op) \(session.dropFirst(3))" + (request?["all"] as? Bool == true ? " all" : "")
            }
        }
        func say(_ kind: String, _ session: String) { machine.say(#"{"t":"\#(kind)","session":"w1:\#(session)"}"#) }
        XCTAssertTrue(machine.commands[0].hasSuffix("attach --sessions --watch 'w1:p6:0'"), "\(machine.commands)")
        XCTAssertEqual(asked(), [], "nothing goes ahead of the one on screen")
        say("synced", "p6")
        XCTAssertEqual(asked(), ["watch p1", "watch p2", "watch p3", "watch p4"])
        say("more", "p1")
        XCTAssertEqual(asked(), ["watch p5"], "the newest of each before more of any")
        say("more", "p2")
        XCTAssertEqual(asked(), ["more p1"])
        shown = "w1:p2"
        machine.follower.hurry("w1:p2")
        XCTAssertEqual(asked(), ["more p2 all"])
        say("more", "p3")
        XCTAssertEqual(asked(), [], "the rest wait for the one on screen")
        say("synced", "p2")
        XCTAssertEqual(asked(), ["more p3"])
        watching.forEach { $0.cancel() }
        for task in watching { await task.value }
    }

    func testTheFollowersErrorsSurfaceAndAStaleHelperIsRefused() async {
        let error = #"{"message":"Session log: locked","op":"watch","t":"error"}"#
        let machine = Scripted([([hello, error], 1), ([#"{"protocol":3,"t":"hello"}"#, item(seq: 1)], -1)])
        var lines: [String] = [], problems: [String] = []
        await run(machine, until: 2) {
            await machine.follower.watch("w1:p1", from: { 0 }, line: { lines.append($0) }, problem: { problems.append($0) })
        }
        XCTAssertEqual(lines, [hello])
        XCTAssertEqual(problems, ["Session log: locked", "it broke", SessionLog.unknown(3)])
        XCTAssertEqual(machine.streams, 2, "a refused helper is not asked again")
    }

    func testTheSessionsSayWhenTheFollowerAnswers() async {
        let machine = Scripted([([hello, #"{"t":"session","session":"w1:p1"}"#], -1)])
        var online: [Bool] = [], lines = 0
        await run(machine, until: 2) {
            await machine.follower.sessions { online.append($0) } line: { _ in lines += 1 }
        }
        XCTAssertEqual(online, [true, false])
        XCTAssertEqual(lines, 2)
    }

    /// A Host that stops answering, as one does to a sleeping Mac, is retried quietly; a run of
    /// drops with the network up is told once.
    func testDropsAreToldOnlyWhenTheyRepeatWithTheNetworkUp() async {
        for online in [true, false] {
            let machine = Scripted([([hello], 255)] + Array(repeating: ([], 255), count: 6))
            machine.online = online
            var problems: [String] = []
            await run(machine, until: 8) {
                await machine.follower.watch("w1:p1", from: { 0 }, line: { _ in }, problem: { problems.append($0) })
            }
            XCTAssertEqual(problems, online ? ["it broke"] : [])
        }
    }

    func testAFileFollowEndsWithItsAgentSession() async {
        let machine = Scripted([([], -1), ([#"{"t":"cursor","cursor":"9:/t.jsonl"}"#], 0)])
        var problems: [String] = []
        await machine.follower.follow(file: "/t.jsonl", agent: .claude, from: { machine.streams > 0 ? "9:/t.jsonl" : nil },
                                      line: { _ in }, problem: { problems.append($0) })
        XCTAssertEqual(problems, ["This Agent session has ended."])
        XCTAssertTrue(machine.commands[1].hasSuffix("follow --file '/t.jsonl' --agent claude --since '9:/t.jsonl'"), machine.commands[1])
    }

    func testSendsGoToTheFollowerQuotedAndSayWhyTheyFailed() async {
        let machine = Scripted([])
        let sent = await machine.follower.send("it's done", id: "sent.1", to: "w1:p1")
        XCTAssertNil(sent)
        XCTAssertTrue(machine.commands[0].hasSuffix(#"send 'w1:p1' 'sent.1' 'it'\''s done'"#), machine.commands[0])
        machine.answer = Ran(status: 1, out: "", err: "no menu is open in pane w1:p1")
        let failed = await machine.follower.permit(true, in: "w1:p1")
        XCTAssertEqual(failed, "no menu is open in pane w1:p1")
        XCTAssertTrue(machine.commands[1].hasSuffix("permit 'w1:p1' 'allow'"), machine.commands[1])
    }
}

final class HelperInstallerTests: XCTestCase {
    private let published = Helper.Published(version: "sesh-transcript 2", url: "https://example.com/", sha256: ["linux-x86_64": "abc"])

    @MainActor
    private func plan(_ out: String, status: Int32 = 0, local: Bool = false) -> HelperInstaller.Plan {
        HelperInstaller.plan(Ran(status: status, out: out, err: "no route"), on: "box", version: "sesh-transcript 2", local: local, published: published)
    }

    @MainActor
    func testTheProbeDecidesWhatTheMachineNeeds() {
        XCTAssertEqual(plan("Linux x86_64\nsesh-transcript 2\n"), .ready)
        XCTAssertEqual(plan("Linux x86_64\nsesh-transcript 1\n"), .download("linux-x86_64"))
        XCTAssertEqual(plan("Linux x86_64\n\n"), .download("linux-x86_64"))
        XCTAssertEqual(plan("Linux x86_64\n\n", local: true), .local(platform: "Linux x86_64"))
        XCTAssertEqual(plan("Darwin arm64\n\n"), .failed("Sesh has no helper for Darwin arm64 on box."))
        XCTAssertEqual(plan("", status: 255), .failed("no route"))
    }

    @MainActor
    func testSeshMuxIsReplacedOnlyByANewerBuild() {
        let replaces = { (found: String, build: UInt64?) in
            HelperInstaller.replacesMux(found: found, noted: "aaa", build: build, version: "bbb")
        }
        XCTAssertTrue(replaces("", 20261104120000))
        XCTAssertTrue(replaces("sesh-mux 0.1.0", 20261104120000))
        XCTAssertTrue(replaces("sesh-mux 0.1.0 api 1 build 20261101000000", 20261104120000))
        XCTAssertFalse(replaces("sesh-mux 0.1.0 api 1 build 20261104120000", 20261104120000))
        XCTAssertFalse(replaces("sesh-mux 0.1.0 api 2 build 20261201000000", 20261104120000))
        XCTAssertTrue(replaces("sesh-mux 0.1.0", nil))
        XCTAssertFalse(HelperInstaller.replacesMux(found: "", noted: "bbb", build: nil, version: "bbb"))
    }

    func testBuildsOfOneFollowerShareItsCache() {
        XCTAssertEqual(Helper.follower(of: "sesh-transcript 0.1.0+932cb2c6076a8838.p4-s1"), "p4-s1")
        XCTAssertEqual(Helper.follower(of: "sesh-transcript 0.1.0+25b5aeb667961443.p4-s1"), "p4-s1")
        XCTAssertEqual(Helper.follower(of: "sesh-transcript 0.1.0+bd98cab2566d1d05"), "sesh-transcript 0.1.0+bd98cab2566d1d05")
    }
}
