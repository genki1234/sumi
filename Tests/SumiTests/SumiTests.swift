import Foundation
import XCTest
@testable import Sumi

final class SumiTests: XCTestCase {

    func testPathLinkifierWrapsAgentPathsAndLineColumns() {
        var linkifier = PathLinkifier()
        let base = URL(fileURLWithPath: "/tmp/project", isDirectory: true)
        let known: Set<String> = ["src/app.ts", ".agents/rule.md"]
        let resolve: (String) -> URL? = { candidate in
            known.contains(candidate) ? base.appendingPathComponent(candidate) : nil
        }

        let input = Array("⎿  M  src/app.ts:42:7 and 「.agents/rule.md」を参照。\n".utf8)
        let output = String(decoding: linkifier.process(input[...], holdTrailingWord: false, resolve: resolve), as: UTF8.self)

        XCTAssertTrue(output.contains("\u{1B}]8;;file:///tmp/project/src/app.ts#42:7\u{1B}\\src/app.ts:42:7\u{1B}]8;;\u{1B}\\"))
        XCTAssertTrue(output.contains("「\u{1B}]8;;file:///tmp/project/.agents/rule.md\u{1B}\\.agents/rule.md\u{1B}]8;;\u{1B}\\」"))
    }

    func testPathLinkifierPreservesEscapeSequencesAndSplitReads() {
        var linkifier = PathLinkifier()
        let resolve: (String) -> URL? = { $0 == "src/main.swift" ? URL(fileURLWithPath: "/repo/src/main.swift") : nil }

        let part1 = Array("\u{1B}[32mUpdate(\u{1B}[0msrc/ma".utf8)
        let part2 = Array("in.swift:10)\n".utf8)

        var bytes = linkifier.process(part1[...], holdTrailingWord: true, resolve: resolve)
        XCTAssertTrue(linkifier.hasPendingWord)
        bytes += linkifier.process(part2[...], holdTrailingWord: false, resolve: resolve)
        XCTAssertFalse(linkifier.hasPendingWord)

        let text = String(decoding: bytes, as: UTF8.self)
        XCTAssertTrue(text.contains("\u{1B}[32mUpdate(\u{1B}[0m\u{1B}]8;;file:///repo/src/main.swift#10\u{1B}\\src/main.swift:10\u{1B}]8;;\u{1B}\\)"))
    }

    func testPathLinkifierSkipsExistingProgramOSC8Links() {
        var linkifier = PathLinkifier()
        let resolve: (String) -> URL? = { _ in URL(fileURLWithPath: "/repo/src/app.ts") }

        let existing = "\u{1B}]8;;https://example.com\u{1B}\\src/app.ts\u{1B}]8;;\u{1B}\\\n"
        let bytes = linkifier.process(Array(existing.utf8)[...], holdTrailingWord: false, resolve: resolve)
        XCTAssertEqual(String(decoding: bytes, as: UTF8.self), existing)
    }

    func testFuzzyMatcherPrefersWordBoundariesAndExactMatches() {
        func utf16(_ s: String) -> [UInt16] { Array(s.lowercased().utf16) }
        func raw16(_ s: String) -> [UInt16] { Array(s.utf16) }

        let q = utf16("plc")
        let boundary = FuzzyMatcher.match(q, raw16("PathLinkController.swift"))
        let scattered = FuzzyMatcher.match(q, raw16("apple_lemon_cat_extra.swift"))
        XCTAssertNotNil(boundary)
        XCTAssertNotNil(scattered)
        XCTAssertGreaterThan(boundary!.score, scattered!.score)
        XCTAssertEqual(boundary!.positions, [0, 4, 8])

        XCTAssertNil(FuzzyMatcher.match(utf16("xyz"), raw16("MainMenu.swift")))
    }

    func testLanguageCatalogRecognizesExtensionsFilenamesAndShebangs() {
        XCTAssertEqual(Language(url: URL(fileURLWithPath: "/tmp/App.swift"))?.displayName, "Swift")
        XCTAssertEqual(Language(url: URL(fileURLWithPath: "/tmp/Makefile"))?.displayName, "Makefile")
        XCTAssertEqual(Language(url: URL(fileURLWithPath: "/tmp/index.ts"))?.indentWidth, 2)
        XCTAssertEqual(Language(url: URL(fileURLWithPath: "/tmp/server.py"))?.indentWidth, 4)

        let script = Language(url: URL(fileURLWithPath: "/tmp/run-task"), source: "#!/usr/bin/env python3\nprint('ok')\n")
        XCTAssertEqual(script?.id, "Python")
    }
}
