import XCTest

final class SyntaxTests: XCTestCase {
    func testAnExtensionNamesItsGrammar() {
        XCTAssertEqual(Syntax.language(of: "/a/main.rs", firstLine: nil), "rust")
        XCTAssertEqual(Syntax.language(of: "App.TSX", firstLine: nil), "tsx")
        XCTAssertEqual(Syntax.language(of: "x.h", firstLine: nil), "c")
    }

    func testAWellKnownNameNamesItsGrammar() {
        XCTAssertEqual(Syntax.language(of: "/srv/Dockerfile", firstLine: nil), "dockerfile")
        XCTAssertEqual(Syntax.language(of: "~/.zshrc", firstLine: nil), "bash")
    }

    func testAShebangNamesTheGrammarOfItsProgram() {
        XCTAssertEqual(Syntax.language(of: "run", firstLine: "#!/usr/bin/env python3"), "python")
        XCTAssertEqual(Syntax.language(of: "run", firstLine: "#!/usr/bin/env -S deno run"), "typescript")
        XCTAssertEqual(Syntax.language(of: "run", firstLine: "#!/bin/sh"), "bash")
        XCTAssertNil(Syntax.language(of: "run", firstLine: "#!/usr/bin/awk -f"))
        XCTAssertNil(Syntax.language(of: "notes", firstLine: "hello"))
    }
}
