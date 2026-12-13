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
        let names = [" space .txt", "'single' \"double\".txt", "한글.txt", "cafe\u{301}.txt", "\u{301}accent.txt", "👩🏽‍💻.txt", String(repeating: "x", count: 240), "Icon\r"]
        for name in names { _ = try file(name) }
        let disk = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertEqual(Set(disk.map { Data($0.utf8) }), Set(names.map { Data($0.utf8) }))
        let snapshot = try InputScanner.scan(root)
        let folder = root.lastPathComponent
        let expected = [folder] + disk.map { folder + "/" + $0 }
        XCTAssertEqual(Set(snapshot.entries.map { Data($0.path.utf8) }), Set(expected.map { Data($0.utf8) }))
        for name in disk {
            let selected = try InputScanner.scan(root.appendingPathComponent(name))
            XCTAssertEqual(selected.entries.count, 1)
            XCTAssertEqual(Data(try XCTUnwrap(selected.entries.first).path.utf8), Data(name.utf8))
        }
    }
    func testRejectsLFAndOtherCRAtRootAndNested() throws {
        for name in ["bad\nname", "bad\rname", "other\r", "Icon\n", "prefix\rIcon\r"] {
            let url = try file(name); reject(url); reject(root)
            try FileManager.default.removeItem(at: url)
        }
    }
    func testRejectsCRLFInFilesAndFoldersBeforeCompression() throws {
        let bad = try file("bad\r\nname")
        let normal = try file("normal.txt")
        reject(bad)
        reject(root)
        XCTAssertThrowsError(try InputScanner.scanInputs([normal, bad])) {
            guard case KkukError.unsupportedFileName(let path) = $0 else { return XCTFail("Unexpected error: \($0)") }
            XCTAssertEqual(path, "bad\r\nname")
        }
        let folder = root.appendingPathComponent("Icon\r\n")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        reject(folder)
    }
    func testInvalidRootStopsBeforeChildrenAndRemainingSelections() throws {
        let folder = root.appendingPathComponent("first\nfolder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data().write(to: folder.appendingPathComponent("child\rname"))
        // Visiting the second selection would raise inputMissing instead.
        let missing = root.appendingPathComponent("missing")
        XCTAssertThrowsError(try InputScanner.scanInputs([folder, missing])) {
            guard case KkukError.unsupportedFileName(let path) = $0 else { return XCTFail("Unexpected error: \($0)") }
            XCTAssertEqual(path, "first\nfolder")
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

    func testMultipleSelectionUsesFallbackNameForParentWithLineBreaks() throws {
        for name in ["parent\nfolder", "parent\rfolder", "parent\r\nfolder"] {
            let folder = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let files = ["a", "b"].map { folder.appendingPathComponent($0) }
            for file in files { try Data([1]).write(to: file) }
            let snapshot = try InputScanner.scanInputs(files)
            var destination = ArchiveDestination(snapshot: snapshot, nameLimit: 255)
            XCTAssertEqual(try destination.next(), folder.appendingPathComponent("Archive.7z"))
            XCTAssertEqual(try destination.next().lastPathComponent, "Archive (2).7z")
        }
    }

    func testScannerIncludesHiddenAndEmptyFoldersWithoutFollowingLinks() throws {
        let folder = root.appendingPathComponent("input")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("empty"), withIntermediateDirectories: true)
        try Data().write(to: folder.appendingPathComponent(".hidden"))
        let outside = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("do not traverse this".utf8).write(to: outside.appendingPathComponent("secret.txt"))
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("outside-link").path, withDestinationPath: "../outside")
        let snapshot = try InputScanner.scan(folder)
        XCTAssertTrue(snapshot.archivePaths.contains("input/empty"))
        XCTAssertTrue(snapshot.archivePaths.contains(folder.lastPathComponent + "/.hidden"), "\(snapshot.archivePaths.sorted())")
        XCTAssertFalse(snapshot.archivePaths.contains { $0.hasSuffix("secret.txt") })
        XCTAssertEqual(snapshot.entries.first { $0.path.hasSuffix("outside-link") }?.linkTarget, "../outside")
    }

    func testHostIsCheckedBeforeFileURLStandardization() throws {
        let local = try file("local.txt")
        var parts = try XCTUnwrap(URLComponents(url: local, resolvingAgainstBaseURL: false))
        parts.host = "LOCALHOST"
        XCTAssertEqual(try InputScanner.scan(try XCTUnwrap(parts.url)).entries, try InputScanner.scan(local).entries)
        parts.host = "example.invalid"
        let remote = try XCTUnwrap(parts.url)
        XCTAssertThrowsError(try InputScanner.scanInputs([local, remote])) {
            guard case KkukError.inputMissing = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
    }

    func testRejectsMissingInputAndSystemRoot() throws {
        XCTAssertThrowsError(try InputScanner.scan(root.appendingPathComponent("missing"))) {
            guard case KkukError.inputMissing = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
        XCTAssertThrowsError(try InputScanner.scan(URL(fileURLWithPath: "/"))) {
            guard case KkukError.systemRoot = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
    }

    func testMultipleSelectionRejectsDifferentFoldersAndEmptySelection() throws {
        let a = root.appendingPathComponent("a")
        let other = root.appendingPathComponent("other")
        try Data().write(to: a)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        let b = other.appendingPathComponent("b")
        try Data().write(to: b)
        XCTAssertThrowsError(try InputScanner.scanInputs([a,b])) { error in
            guard case KkukError.differentInputLocations = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertThrowsError(try InputScanner.scanInputs([]))
    }
}
