import Foundation
import XCTest
import KkukCore

// Progress callbacks cannot throw. Report setup failures at the test's call site.
func writeFixture(_ data: Data, to url: URL, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertNoThrow(try data.write(to: url), file: file, line: line)
}

func checkArchiveCompletion(_ events: [ArchiveProgress], _ result: ArchiveResult) throws {
    let final = try XCTUnwrap(events.last)
    XCTAssertEqual(final.stage, .finished)
    XCTAssertEqual(final.fraction, 1)
    XCTAssertEqual(final.bestBytes, result.archiveBytes)
    XCTAssertTrue(events.dropLast().allSatisfy { $0.stage != .finished && (0.0..<1.0).contains($0.fraction) })
    let fractions = events.map(\.fraction)
    XCTAssertEqual(fractions, fractions.sorted())
    let sizes = result.trials.map(\.archiveBytes)
    XCTAssertEqual(sizes.min(), result.archiveBytes)
    XCTAssertEqual(sizes.firstIndex(of: result.archiveBytes), result.selectedIndex)
}
