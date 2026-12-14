import StatusCore
import XCTest

final class LineFitTests: XCTestCase {
    /// One character, one unit: the widths in these tests are character counts.
    private func fit(_ text: String, _ width: Double, lines: Int = 2) -> [String] {
        LineFit.lines(text, maxLines: lines, width: width) { Double($0.count) }
    }

    func testShortTextIsOneLine() {
        XCTAssertEqual(fit("готово", 20), ["готово"])
    }

    func testBreaksOnlyAtSpaces() {
        XCTAssertEqual(fit("поправь плитки оверлея", 15), ["поправь плитки", "оверлея"])
    }

    func testThirdLineBecomesAnEllipsisOnTheSecond() {
        XCTAssertEqual(fit("aa bb cc dd ee ff gg", 5), ["aa bb", "cc…"])
    }

    func testTrailingPunctuationGoesBeforeTheEllipsis() {
        XCTAssertEqual(fit("В том же дереве, где сделана задача", 16), ["В том же дереве,", "где сделана…"])
        XCTAssertEqual(fit("раз два, три четыре", 9, lines: 1), ["раз два…"])
    }

    func testIdIsNeverSplitAtItsHyphens() {
        // 20 characters: fits a 20-wide line whole, so it moves down whole.
        XCTAssertEqual(fit("где сделана t-261214-124522-040a, поправь", 21),
                       ["где сделана", "t-261214-124522-040a…"])
    }

    func testWordWiderThanALineIsCutNotSplit() {
        XCTAssertEqual(fit("t-261214-124522-040a поправь", 10), ["t-261214…", "поправь"])
    }

    /// A long path or URL with no spaces is measured a handful of times, not
    /// once per character: the tile measures its text on every redraw.
    func testLongWordTakesFewMeasurements() {
        var calls = 0
        let word = String(repeating: "a", count: 300)
        let lines = LineFit.lines(word, maxLines: 2, width: 20) { calls += 1; return Double($0.count) }
        XCTAssertEqual(lines, [String(repeating: "a", count: 19) + "…"])
        XCTAssertLessThanOrEqual(calls, 12)
    }

    func testWhitespaceAndEmptyText() {
        XCTAssertEqual(fit("  раз\n\nдва\tтри  ", 20), ["раз два три"])
        XCTAssertEqual(fit("   ", 20), [])
        XCTAssertEqual(fit("раз", 20, lines: 0), [])
    }

    /// Whatever the text: no line is wider than asked, there are at most
    /// `maxLines`, and every line is whole words of the text in order, the
    /// last word possibly cut short with "…".
    func testLinesAreWholeWordsAndFit() {
        let texts = [
            "В том же дереве, где сделана t-261214-124522-040a, поправь UI плиток, чтобы было аккуратно и красиво",
            "✓ Готово: поправил вёрстку плиток, тесты зелёные, сборка переустановлена",
            "переустановиоверлейиубедисьчтозапущенановаясборка коротко",
        ]
        for text in texts {
            let words = text.split(separator: " ").map(String.init)
            for width in stride(from: 6.0, through: 40, by: 1) {
                let lines = fit(text, width)
                XCTAssertLessThanOrEqual(lines.count, 2)
                var k = 0
                for line in lines {
                    XCTAssertLessThanOrEqual(Double(line.count), width, "\(line) wider than \(width)")
                    for part in line.split(separator: " ").map(String.init) {
                        guard k < words.count else { return XCTFail("extra word \(part)") }
                        if part.hasSuffix("…") {
                            XCTAssertTrue(words[k].hasPrefix(String(part.dropLast()).trimmingCharacters(in: .punctuationCharacters)),
                                          "\(part) is not the start of \(words[k])")
                        } else {
                            XCTAssertEqual(part, words[k])
                        }
                        k += 1
                    }
                }
            }
        }
    }
}
