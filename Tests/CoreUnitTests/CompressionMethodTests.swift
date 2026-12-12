import Foundation
import XCTest
@testable import KkukCore

final class CompressionMethodTests: XCTestCase {
    func testCandidatePolicyUsesNonemptyRegularFilesOnly() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let preset = CompressionPreset(dictionaryMiB: 64)
        func methods() throws -> [CompressionMethod] {
            CompressionMethod.alternatives(for: try InputScanner.scan(root), preset: preset)
        }
        try Data([1, 2]).write(to: root.appendingPathComponent("image.png"))
        try Data().write(to: root.appendingPathComponent("empty.swift"))
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("link.csv").path,
                                  withDestinationPath: "image.png")
        XCTAssertEqual(try methods(), [])
        try Data([3]).write(to: root.appendingPathComponent("data.bin"))
        XCTAssertEqual(try methods(), [.lzma2LC4])
        try Data("source".utf8).write(to: root.appendingPathComponent("README.MD"))
        XCTAssertEqual(try methods(), [.ppmd16, .lzma2LC4])
        try Data("A,1".utf8).write(to: root.appendingPathComponent("row.CSV"))
        XCTAssertEqual(try methods(), [.ppmd16, .lzma2LC4])
    }

    func testPPMdUsesAFixedMemoryModelAndNoLZMAOptions() {
        let preset = CompressionPreset(dictionaryMiB: 256)
        XCTAssertEqual(CompressionMethod.ppmd16.arguments(for: preset), ["-m0=PPMd:o=16:mem=64m", "-mx=9"])
        XCTAssertEqual(CompressionMethod.ppmd16.requiredBudget(for: preset), 896 * 1_048_576)
        XCTAssertEqual(CompressionMethod.lzma2LC4.requiredBudget(for: preset), preset.estimatedMemoryBytes)
    }
}
