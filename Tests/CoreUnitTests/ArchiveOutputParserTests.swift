import Foundation
import XCTest
@testable import KkukCore

final class ArchivePathParserTests: XCTestCase {
    private func bytes(_ paths: Set<String>) -> Set<Data> { Set(paths.map { Data($0.utf8) }) }

    func testEveryReadBoundaryPreservesUTF8AndLiteralCarriageReturn() {
        let paths = [" folder /한글/한글.txt", "'quote' \"double\".txt", "👩🏽‍💻.txt", "nested/Icon\r"]
        let stream = Data(("Size = 10\n" + paths.map { "Path = " + $0 + "\nSize = 1\n\n" }.joined()).utf8)
        for boundary in 0...stream.count {
            var parser = ArchivePathParser()
            parser.consume(stream.prefix(boundary)); parser.consume(stream.dropFirst(boundary))
            XCTAssertEqual(bytes(parser.finish()), Set(paths.map { Data($0.utf8) }), "split=\(boundary)")
        }
    }

    func testBytewiseListingPreservesLiteralCarriageReturnsAndUnicodeSeparators() {
        let paths = ["folder/Icon\r", "Icon", "마지막/Icon\r", "폴더/메모😀.txt", "folder/line\u{2028}separator",
                     "paragraph\u{2029}name.txt", "next\u{0085}line.txt", "vertical\u{000B}tab.txt", "form\u{000C}feed.txt"]
        let records = paths.map { "Path = \($0)\nSize = 1\n\n" }.joined()
        let listing = "Type = 7z\n" + records + "Path = last"
        var parser = ArchivePathParser()
        for byte in listing.utf8 { parser.consume(Data([byte])) }
        XCTAssertEqual(bytes(parser.finish()), Set((paths + ["last"]).map { Data($0.utf8) }))
    }

    func testUnterminatedLastRecordAndNonPathRecords() {
        var parser = ArchivePathParser()
        parser.consume(Data(("Comment = Path = fake\n" + String(repeating: "x", count: 100_000) + "\nPath = real/끝").utf8))
        XCTAssertEqual(bytes(parser.finish()), [Data("real/끝".utf8)])
    }

    func testNFCAndNFDBytesArePreservedInSeparateListings() {
        for name in ["café", "cafe\u{301}", "한글", "한글"] {
            var parser = ArchivePathParser()
            parser.consume(Data("Path = \(name)\n".utf8))
            XCTAssertEqual(bytes(parser.finish()), [Data(name.utf8)])
        }
    }
}

final class CompressionProgressParserTests: XCTestCase {
    func testProgressParserHandlesSplitTokensAndIgnoresUnrelatedNumbers() {
        var parser = CompressionProgressParser()
        XCTAssertNil(parser.consume(Data("7-Zip 26.03 2026\n 5".utf8)))
        XCTAssertEqual(parser.consume(Data("0%".utf8)), 0.5)
        XCTAssertNil(parser.consume(Data("\u{0008} 10".utf8)))
        XCTAssertNil(parser.consume(Data("0".utf8)))
        XCTAssertEqual(parser.consume(Data("%".utf8)), 1)
        XCTAssertNil(parser.consume(Data("\n1234".utf8)))
        XCTAssertNil(parser.consume(Data("% name99%".utf8)))
        XCTAssertEqual(parser.consume(Data("\r 0%\u{0008} 7%".utf8)), 0.07)
    }
}
