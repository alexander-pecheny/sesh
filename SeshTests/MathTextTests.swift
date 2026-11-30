import XCTest

final class MathTextTests: XCTestCase {
    private func formulas(_ markdown: String) -> [String] { MathText.extract(markdown).formulas.map(\.latex) }

    func testFormulasAreFoundOutsideCodeAndPricesAreLeftAlone() {
        XCTAssertEqual(formulas("силы $B$ и $Q_{i}^*$"), ["B", "Q_{i}^*"])
        XCTAssertEqual(formulas("it costs $5 and $10 today"), [])
        XCTAssertEqual(formulas("$10, and `$code$` stays code"), [])
        XCTAssertEqual(formulas("`$x$` and\n```\n$y$\n```\nthen $z$"), ["z"])
        XCTAssertEqual(formulas("$$\n\\frac{a}{b}\n$$ and \\(c\\) and \\[d\\]"), ["\\frac{a}{b}", "c", "d"])
        XCTAssertEqual(MathText.extract("$$x$$").formulas.map(\.display), [true])
    }

    func testShellAndRegexTextIsNotTakenForFormulas() {
        XCTAssertEqual(formulas(#"see ~/Ask\ Eppo\ experiments\ \(11_30_2026\ 6：55：03\ PM\).html"#), [])
        XCTAssertEqual(formulas(#"cd "$ROOT" && export PATH="$HOME/.cargo/bin:$PATH""#), [])
        XCTAssertEqual(formulas(#"n=$(wc -l < "$f") and ${A:-$B} and $USER:$HOME"#), [])
        XCTAssertEqual(formulas(#"match '\.py$|\.ipynb$' or re.compile(r"music \(26\)")"#), [])
        XCTAssertEqual(formulas("at Foo$$Lambda$2680.run and Bar$$x$$"), [])
    }

    func testFormulasNextToPunctuationAreStillFound() {
        XCTAssertEqual(formulas("($x^2$), $y$-axis, $f'(x)$. \\(a+b\\): ok"), ["x^2", "y", "f'(x)", "a+b"])
        XCTAssertEqual(formulas("так $(a+b)^2$, и $\\{x\\}$!"), ["(a+b)^2", "\\{x\\}"])
    }

    func testPlaceholdersGoBackAsWritten() {
        let text = "a $b_1$ c \\(d\\)"
        let (protected, found) = MathText.extract(text)
        XCTAssertFalse(protected.contains("_"))
        XCTAssertEqual(MathText.restore(protected, found), text)
    }

    func testFormulasAreRewrittenIntoWhatSwiftMathReads() {
        XCTAssertEqual(MathText.forSwiftMath("\\Bigl(1 - \\bigl\\{x\\bigr\\}\\Bigr)"), "\\left(1 - \\left\\{x\\right\\}\\right)")
        XCTAssertEqual(MathText.forSwiftMath("\\Big| x \\Bigm| \\bigodot"), "| x | \\bigodot")
        XCTAssertEqual(MathText.forSwiftMath("\\text{возьмёт Ёлку}"), "\\text{возьмет Елку}")
    }
}
