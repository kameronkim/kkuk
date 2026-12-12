import Foundation
import Darwin
import XCTest
@testable import KkukCore

final class InputScannerPathTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("kkuk-path-unit-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }
    private func file(_ name: String) throws -> URL {
        let path = root.path + "/" + name
        let descriptor = path.withCString { Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL, 0o600) }
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: Data(name.utf8)); try handle.close()
        return root.appendingPathComponent(name)
    }
    private func reject(_ url: URL) {
        XCTAssertThrowsError(try InputScanner.scan(url)) {
            guard case KkukError.unsupportedFileName = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
    }
    func testNamesMatchActualDirectoryEntryBytes() throws {
        let names = [" space .txt", "'single' \"double\".txt", "한글.txt", "cafe\u{301}.txt", "👩🏽‍💻.txt", String(repeating: "x", count: 240), "Icon\r"]
        for name in names { _ = try file(name) }
        let disk = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertEqual(Set(disk.map { Data($0.utf8) }), Set(names.map { Data($0.utf8) }))
        let snapshot = try InputScanner.scan(root)
        let descendants = snapshot.entries.filter { $0.path.contains("/") }.map { String($0.path.dropFirst(root.lastPathComponent.count + 1)) }
        XCTAssertEqual(Set(descendants.map { Data($0.utf8) }), Set(disk.map { Data($0.utf8) }))
        for name in disk {
            let selected = try InputScanner.scan(root.appendingPathComponent(name))
            XCTAssertEqual(selected.entries.count, 1)
            XCTAssertEqual(Data(try XCTUnwrap(selected.entries.first).path.utf8), Data(name.utf8))
        }
    }
    func testRejectsLFAndOtherCRAtRootAndNested() throws {
        for name in ["bad\nname", "bad\rname"] {
            let url = try file(name); reject(url); reject(root)
            try FileManager.default.removeItem(at: url)
        }
    }
    func testCRLFRejectionKnownGap() throws {
        let url = try file("bad\r\nname")
        // Current String.contains(Character) misses the combined CRLF grapheme.
        // Strict expected failure documents a reproduced gap without changing product policy.
        // Remove this annotation when the scalar-based rejection proposal is adopted.
        XCTExpectFailure("CRLF is one grapheme; the scanner currently accepts it") {
            reject(url); reject(root)
        }
    }
    func testIconCRMustBeRegularFileNotDirectoryOrSymlink() throws {
        let icon = root.appendingPathComponent("Icon\r")
        try FileManager.default.createDirectory(at: icon, withIntermediateDirectories: false)
        reject(icon); reject(root); try FileManager.default.removeItem(at: icon)
        let target = try file("target")
        try FileManager.default.createSymbolicLink(at: icon, withDestinationURL: target)
        reject(icon); reject(root)
    }
    func testSymlinkDoesNotTraverseExternalContents() throws {
        let target = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try Data("outside".utf8).write(to: target.appendingPathComponent("not-selected"))
        let link = root.appendingPathComponent("선택 링크")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "outside")
        let snapshot = try InputScanner.scan(link)
        XCTAssertEqual(snapshot.entries.count, 1)
        XCTAssertEqual(snapshot.entries.first?.linkTarget, "outside")
        XCTAssertEqual(snapshot.entries.first?.isDirectory, false)
    }
    func testMultipleSelectionsDeduplicateAndExcludeUnselectedSibling() throws {
        let a = try file("A"), b = try file("B"); _ = try file("unselected")
        let snapshot = try InputScanner.scanInputs([a, b, a])
        XCTAssertEqual(snapshot.inputs.count, 2)
        XCTAssertEqual(snapshot.archivePaths, ["A", "B"])
    }
}
