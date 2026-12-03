import XCTest

final class FilePathsTests: XCTestCase {
    func testATakenNameGetsTheNextFreeNumber() {
        XCTAssertEqual(FilePaths.free("a.txt", taken: []), "a.txt")
        XCTAssertEqual(FilePaths.free("a.txt", taken: ["a.txt"]), "a 2.txt")
        XCTAssertEqual(FilePaths.free("a.txt", taken: ["a.txt", "a 2.txt"]), "a 3.txt")
    }

    func testAFolderOrDotfileIsNumberedWhole() {
        XCTAssertEqual(FilePaths.free("Photos", taken: ["Photos"]), "Photos 2")
        XCTAssertEqual(FilePaths.free(".zshrc", taken: [".zshrc"]), ".zshrc 2")
    }

    func testAFolderPathClimbsAndJoins() {
        XCTAssertEqual(FilePaths.parent("/a/b/"), "/a/")
        XCTAssertEqual(FilePaths.parent("/a/b.txt"), "/a/")
        XCTAssertEqual(FilePaths.parent("/a/"), "/")
        XCTAssertEqual(FilePaths.name("/a/b/"), "b")
        XCTAssertEqual(FilePaths.join("/a", "b"), "/a/b")
        XCTAssertEqual(FilePaths.bare("/"), "/")
    }
}
