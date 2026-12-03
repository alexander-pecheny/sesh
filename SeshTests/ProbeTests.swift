import XCTest

final class ProbeTests: XCTestCase {
    func testAFolderWithASpaceNamedInAQuotedVariableIsTried() {
        let said = [
            "ARGUMENTS: /Users/u/Recordings/2026-12-03 09-59-18/mix.m4a",
            #"W=/tmp/ab; R='/Users/u/Recordings/2026-12-03 09-59-18'; merge > $W/transcript.txt && cp $W/transcript.txt "$R/transcript.txt""#,
            "cat /tmp/ab/transcript.txt",
        ]
        let folders = Probe.folders(in: said)
        XCTAssertEqual(folders.first, "/Users/u/Recordings/2026-12-03 09-59-18/")
        XCTAssertTrue(folders.contains("/tmp/ab/"))
        XCTAssertFalse(folders.contains("/"))
    }

    func testTheLastNamedFolderComesFirstAndWordsWithSlashesAreSkipped() {
        let folders = Probe.folders(in: ["see `~/notes/a.md`", "and/or (/var/log/x.log)"])
        XCTAssertEqual(folders, ["/var/log/x.log/", "/var/log/", "/var/", "~/notes/a.md/", "~/notes/", "~/"])
    }

    func testTheProbeStopsAtTheFirstFileThatExists() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "probe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "transcript.txt").path
        FileManager.default.createFile(atPath: file, contents: Data())
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", Probe.command([folder.path + "/missing.txt", file, file])]
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), file)
    }
}
