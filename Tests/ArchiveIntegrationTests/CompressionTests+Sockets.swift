import Foundation
import Darwin
import XCTest
import KkukTestSupport
@testable import KkukCore

extension CompressionTests {
    func testFinderIconSocketIsRejectedBeforeExclusion() throws {
        let folder = URL(fileURLWithPath: "/private/tmp/kkuk-icon-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let socket = try bindSocket(at: folder.appendingPathComponent("Icon\r"))
        defer { Darwin.close(socket) }
        try Data("keep".utf8).write(to: folder.appendingPathComponent("Icon"))
        XCTAssertThrowsError(try InputScanner.scan(folder)) {
            guard case KkukError.unsupportedFileName = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("Icon")), Data("keep".utf8))
    }

    private func socketFixture(_ name: String = "fsmonitor--daemon.ipc") throws -> (URL, Int32) {
        let folder = URL(fileURLWithPath: "/private/tmp/ks-" + UUID().uuidString.prefix(8) + "/project [*]")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent(".git"), withIntermediateDirectories: true)
        do { return (folder, try bindSocket(at: folder.appendingPathComponent(".git/" + name))) }
        catch {
            try? FileManager.default.removeItem(at: folder.deletingLastPathComponent())
            throw error
        }
    }

    func testThousandsOfSocketsUseListFileAndPreserveLiteralNames() throws {
        let engine = try requireEngineURL()
        let parent = URL(fileURLWithPath: "/private/tmp/ks-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: parent) }
        let folder = parent.appendingPathComponent(" 한글 [*] \"묶음\" ")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for index in 0..<6000 {
            let name = index == 0 ? " 소켓\"[*]? " : "socket-\(index)"
            let descriptor = try bindSocket(at: folder.appendingPathComponent(name))
            Darwin.close(descriptor)
        }
        let filename = " regular\"[*]?.sock "
        let bytes = Data("keep the regular file".utf8)
        try bytes.write(to: folder.appendingPathComponent(filename))
        let snapshot = try InputScanner.scan(folder)
        XCTAssertEqual(snapshot.excludedPaths.count, 6000)
        let result = try ArchiveJob(engine: engine).executeBesideInput(snapshot: snapshot, preset: preset(snapshot)) { stage, progress in
            if stage == .compressing, progress == 0 {
                do {
                    let temp = try FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil).first { $0.lastPathComponent.hasPrefix(".kkuk-") }
                    let list = try XCTUnwrap(temp).appendingPathComponent("excluded-paths.txt")
                    XCTAssertEqual(try self.permissions(of: list), 0o600)
                    XCTAssertFalse(try self.hasACLEntries(list))
                } catch { XCTFail("Could not inspect exclusion list: \(error)") }
            }
        }
        let restored = parent.appendingPathComponent("restored")
        _ = try ProcessRunner().runCaptured(executable: engine, arguments: ["x", "-y", "-o\(restored.path)", "--", result.url.path])
        XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent(folder.lastPathComponent).appendingPathComponent(filename)), bytes)
        XCTAssertEqual(try InputScanner.scan(folder).entries, snapshot.entries)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: parent.path).contains { $0.hasPrefix(".kkuk-") })
    }

    func testGitFsmonitorSocketExcludedAndExternalLinkPreserved() throws {
        let engine = try requireEngineURL()
        let (folder, descriptor) = try socketFixture()
        defer { Darwin.close(descriptor); try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        try Data("tracked data".utf8).write(to: folder.appendingPathComponent("file.txt"))
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("external-link").path, withDestinationPath: "/private/tmp/external-agent")
        let snapshot = try InputScanner.scan(folder)
        XCTAssertEqual(snapshot.excludedPaths, [folder.lastPathComponent + "/.git/fsmonitor--daemon.ipc"])
        XCTAssertTrue(snapshot.archivePaths.contains(folder.lastPathComponent + "/external-link"))
        let output = snapshot.input.appendingPathExtension("7z")
        _ = try ArchiveJob(engine: engine).executeBesideInput(snapshot: snapshot, preset: preset(snapshot))
        let listing = try ProcessRunner().runCaptured(executable: engine, arguments: ["l", "-slt", "-ba", output.path])
        XCTAssertEqual(listedPaths(listing), snapshot.archivePaths)
        XCTAssertFalse(listing.contains("Path = " + snapshot.excludedPaths[0]))
    }

    func testFsmonitorNamedRegularFileIsKept() throws {
        let engine = try requireEngineURL()
        let folder = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try Data("regular file must be kept".utf8).write(to: folder.appendingPathComponent(".git/fsmonitor--daemon.ipc"))
        let snapshot = try InputScanner.scan(folder)
        XCTAssertTrue(snapshot.excludedPaths.isEmpty)
        XCTAssertTrue(snapshot.archivePaths.contains("project/.git/fsmonitor--daemon.ipc"))
        _ = try ArchiveJob(engine: engine).executeBesideInput(snapshot: snapshot, preset: preset(snapshot))
    }

    func testOtherSocketsAreExcludedByType() throws {
        let engine = try requireEngineURL()
        let (folder, descriptor) = try socketFixture("other.sock")
        defer { Darwin.close(descriptor); try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let contents = Data("regular file".utf8)
        try contents.write(to: folder.appendingPathComponent("regular.sock"))
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("link").path, withDestinationPath: "regular.sock")
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("link.sock").path, withDestinationPath: ".git/other.sock")
        let snapshot = try InputScanner.scan(folder)
        XCTAssertEqual(snapshot.excludedPaths, [folder.lastPathComponent + "/.git/other.sock"])
        XCTAssertTrue(snapshot.archivePaths.contains(folder.lastPathComponent + "/regular.sock"))
        XCTAssertTrue(snapshot.archivePaths.contains(folder.lastPathComponent + "/link.sock"))
        let result = try ArchiveJob(engine: engine).executeBesideInput(snapshot: snapshot, preset: preset(snapshot))
        let listing = try ProcessRunner().runCaptured(executable: engine, arguments: ["l", "-slt", "-ba", result.url.path])
        XCTAssertEqual(listedPaths(listing), snapshot.archivePaths)
        let restored = root.appendingPathComponent("restored")
        try ProcessRunner().run(executable: engine, arguments: ["x", "-y", "-o" + restored.path, "--", result.url.path])
        let copy = restored.appendingPathComponent(folder.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: copy.appendingPathComponent("regular.sock")), contents)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: copy.appendingPathComponent("link").path), "regular.sock")
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.appendingPathComponent(".git/other.sock").path))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("regular.sock")), contents)
        var metadata = stat()
        XCTAssertEqual(lstat(folder.appendingPathComponent(".git/other.sock").path, &metadata), 0)
        XCTAssertEqual(metadata.st_mode & mode_t(S_IFMT), mode_t(S_IFSOCK))
    }
}
