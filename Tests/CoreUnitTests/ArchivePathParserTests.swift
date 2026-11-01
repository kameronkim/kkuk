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
        var parser = ArchivePathParser()
        for byte in stream { parser.consume(Data([byte])) }
        XCTAssertEqual(bytes(parser.finish()), Set(paths.map { Data($0.utf8) }))
    }

    func testExplicitCRLFModeRemovesOnlyRecordTerminator() {
        var parser = ArchivePathParser(lineEnding: .crlf)
        parser.consume(Data("Path = folder/Icon\r\r\nPath = ordinary\r\n".utf8))
        XCTAssertEqual(bytes(parser.finish()), Set([Data("folder/Icon\r".utf8), Data("ordinary".utf8)]))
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
