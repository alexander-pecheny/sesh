import XCTest

final class FileDropTests: XCTestCase {
    private func plan(_ paths: [String] = ["/a/x.txt"], into folder: String = "/b/", sameMachine: Bool = true, near: Bool = true,
                      movable: Bool = true, option: Bool = false, command: Bool = false) -> FileDrop? {
        FileDrop.plan(paths, into: folder, sameMachine: sameMachine, near: near, movable: movable, option: option, command: command)
    }

    func testADropMovesOnTheSameDiskAndCopiesElsewhere() {
        XCTAssertEqual(plan()?.move, true)
        XCTAssertEqual(plan(near: false)?.move, false)
        XCTAssertEqual(plan(sameMachine: false, near: false)?.move, false)
    }

    func testOptionCopiesAndCommandMoves() {
        XCTAssertEqual(plan(option: true)?.move, false)
        XCTAssertEqual(plan(near: false, command: true)?.move, true)
        XCTAssertNil(plan(option: true, command: true))
    }

    func testAFileDroppedWhereItIsStaysUnlessOptionDuplicatesIt() {
        XCTAssertNil(plan(into: "/a/"))
        XCTAssertEqual(plan(into: "/a/", option: true), FileDrop(paths: ["/a/x.txt"], move: false))
        XCTAssertEqual(plan(["/a/x.txt", "/c/y.txt"], into: "/a/")?.paths, ["/c/y.txt"])
        XCTAssertEqual(plan(into: "/a/", sameMachine: false, near: false)?.paths, ["/a/x.txt"])
    }

    func testAFolderNeverGoesIntoItself() {
        XCTAssertNil(plan(["/a/"], into: "/a/"))
        XCTAssertNil(plan(["/a/"], into: "/a/b/", option: true))
        XCTAssertEqual(plan(["/a/"], into: "/ab/")?.move, true)
        XCTAssertEqual(plan(["/a/"], into: "/a/b/", sameMachine: false, near: false)?.move, false)
    }

    func testFilesThatCannotLeaveAreCopied() {
        XCTAssertEqual(plan(movable: false)?.move, false)
        XCTAssertNil(plan(movable: false, command: true))
    }
}
