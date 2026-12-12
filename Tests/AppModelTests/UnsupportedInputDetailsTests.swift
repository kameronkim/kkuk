import Foundation
import Darwin
import XCTest
@testable import KkukCore
@testable import Kkuk

final class UnsupportedInputDetailsTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/private/tmp/kd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }
    private func fifo(_ url: URL) throws {
        guard mkfifo(url.path, 0o600) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }
    private func nested(_ name: String, pipe: String) throws -> URL {
        let folder = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("cache"), withIntermediateDirectories: true)
        try fifo(folder.appendingPathComponent("cache/" + pipe))
        return folder
    }
    private func socket(_ url: URL) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(url.path.utf8) + [0]
        precondition(bytes.count <= MemoryLayout.size(ofValue: address.sun_path))
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0 else { let code = errno; Darwin.close(fd); throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
        return fd
    }
    private func engine() throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["KKUK_7ZZ_PATH"] else { throw XCTSkip("Bundled engine required") }
        return URL(fileURLWithPath: path)
    }
    @MainActor private func until(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(20)
        while !condition() {
            guard Date() < deadline else { throw NSError(domain: "DetailsTimeout", code: 1) }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
    func testTopLevelFIFOAndSocketRemainUnsupportedSelections() throws {
        let pipe = root.appendingPathComponent("selected.pipe"); try fifo(pipe)
        let socketURL = root.appendingPathComponent("selected.sock"); let fd = try socket(socketURL)
        defer { Darwin.close(fd) }
        for input in [pipe, socketURL] {
            XCTAssertThrowsError(try InputScanner.scan(input)) {
                guard case KkukError.unsupportedInput = $0 else { return XCTFail("Unexpected error: \($0)") }
                XCTAssertEqual(TaskPresentation.userFacingError($0), L10n.text("Choose a regular file or folder."))
                XCTAssertNil(TaskPresentation.unsupportedItemPath($0))
            }
        }
        var metadata = stat(); XCTAssertEqual(lstat(pipe.path, &metadata), 0)
        XCTAssertEqual(metadata.st_mode & mode_t(S_IFMT), mode_t(S_IFIFO))
    }
    func testNestedFIFOsHaveDistinctRelativeDetailsButShortSharedSummary() throws {
        for (name, pipe) in [("contains-pipe", "events.pipe"), ("contains-other-pipe", "different.pipe")] {
            let folder = try nested(name, pipe: pipe)
            XCTAssertThrowsError(try InputScanner.scan(folder)) {
                guard case KkukError.unsupportedEntry(let path) = $0 else { return XCTFail("Unexpected error: \($0)") }
                XCTAssertEqual(path, name + "/cache/" + pipe)
                XCTAssertEqual(TaskPresentation.unsupportedItemPath($0), path)
                XCTAssertFalse(path.hasPrefix("/"))
                XCTAssertFalse(path.contains(self.root.path))
                XCTAssertEqual(TaskPresentation.userFacingError($0), L10n.text("This folder contains an unsupported item."))
            }
            var metadata = stat()
            XCTAssertEqual(lstat(folder.appendingPathComponent("cache/" + pipe).path, &metadata), 0)
            XCTAssertEqual(metadata.st_mode & mode_t(S_IFMT), mode_t(S_IFIFO))
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathExtension("7z").path))
        }
    }
    func testRegularFileSymlinkAndInternalSocketPolicyWithRealArchive() throws {
        let folder = root.appendingPathComponent("normal")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let contents = Data("keep regular data".utf8)
        try contents.write(to: folder.appendingPathComponent("data.txt"))
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("link").path, withDestinationPath: "data.txt")
        let endpoint = folder.appendingPathComponent("live.sock"), fd = try socket(endpoint)
        defer { Darwin.close(fd) }
        let snapshot = try InputScanner.scan(folder)
        XCTAssertEqual(snapshot.excludedPaths, ["normal/live.sock"])
        XCTAssertEqual(snapshot.entries.first { $0.path == "normal/link" }?.linkTarget, "data.txt")
        XCTAssertTrue(snapshot.archivePaths.contains("normal/data.txt"))
        let archive = try ArchiveJob(engine: engine()).executeBesideInput(snapshot: snapshot, preset: .select(inputBytes: snapshot.totalBytes, memoryBudgetBytes: 1_073_741_824))
        let restored = root.appendingPathComponent("restored")
        try ProcessRunner().run(executable: engine(), arguments: ["x", "-y", "-o" + restored.path, "--", archive.url.path])
        XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent("normal/data.txt")), contents)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: restored.appendingPathComponent("normal/link").path), "data.txt")
        XCTAssertFalse(FileManager.default.fileExists(atPath: restored.appendingPathComponent("normal/live.sock").path))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("data.txt")), contents)
        var metadata = stat(); XCTAssertEqual(lstat(endpoint.path, &metadata), 0)
        XCTAssertEqual(metadata.st_mode & mode_t(S_IFMT), mode_t(S_IFSOCK))
    }
    func testDetailsRejectAbsoluteTraversalAndNonItemDiagnostics() {
        for path in ["", "/Users/private/secret", "../secret", "root/../secret", "root//secret", "root/./secret", "root/file\nengine log", "root/file\u{0}"] {
            XCTAssertNil(TaskPresentation.unsupportedItemPath(KkukError.unsupportedEntry(relativePath: path)))
        }
        XCTAssertNil(TaskPresentation.unsupportedItemPath(KkukError.unsupportedInput("/private/secret")))
        XCTAssertNil(TaskPresentation.unsupportedItemPath(KkukError.engineFailed(status: 123, details: "/private/secret")))
        let long = "root/" + String(repeating: "긴경로", count: 200) + "/events.pipe"
        XCTAssertEqual(TaskPresentation.unsupportedItemPath(KkukError.unsupportedEntry(relativePath: long)), long)
        XCTAssertFalse(TaskPresentation.userFacingError(KkukError.unsupportedEntry(relativePath: long)).contains(long))
    }
    @MainActor func testFailureRecordsRetainOwnDetailsAcrossContinueAndExclusion() async throws {
        let a = try nested("first", pipe: "A.pipe"), b = try nested("second", pipe: "B.pipe")
        let sentinel = root.appendingPathComponent("existing.7z"), bytes = Data("keep existing archive".utf8)
        try bytes.write(to: sentinel)
        let model = AppModel(engine: try engine())
        var completions = 0; model.onArchiveSucceeded = { completions += 1 }
        model.enqueueFinderInputs([a]); model.enqueueFinderInputs([b])
        try await until { !model.busy && model.failedFinderRequests.count == 1 }
        XCTAssertEqual(model.errorRelativePath, "first/cache/A.pipe")
        XCTAssertEqual(model.failedFinderRequests.first?.relativePath, model.errorRelativePath)
        XCTAssertTrue(model.resumeFinderQueue())
        XCTAssertNil(model.errorRelativePath)
        try await until { !model.busy && model.failedFinderRequests.count == 2 }
        XCTAssertEqual(model.failedFinderRequests.map(\.relativePath), ["first/cache/A.pipe", "second/cache/B.pipe"])
        let ids = model.failedFinderRequests.map(\.id), error = model.error
        XCTAssertTrue(model.dismissFailedFinderRequest(id: ids[0]))
        XCTAssertEqual(model.errorRelativePath, "second/cache/B.pipe")
        XCTAssertEqual(model.error, error)
        XCTAssertTrue(model.dismissFailedFinderRequest(id: ids[1]))
        XCTAssertNil(model.errorRelativePath)
        XCTAssertNil(model.error)
        XCTAssertNil(model.result)
        XCTAssertFalse(model.canFinishSession)
        XCTAssertEqual(completions, 0)
        XCTAssertEqual(try Data(contentsOf: sentinel), bytes)
        for path in [a.appendingPathComponent("cache/A.pipe"), b.appendingPathComponent("cache/B.pipe")] {
            var metadata = stat(); XCTAssertEqual(lstat(path.path, &metadata), 0)
            XCTAssertEqual(metadata.st_mode & mode_t(S_IFMT), mode_t(S_IFIFO))
        }
    }
    @MainActor func testManualErrorDoesNotInheritPreviousFinderDetails() async throws {
        let a = try nested("first", pipe: "events.pipe"), model = AppModel(engine: try engine())
        model.enqueueFinderInputs([a])
        try await until { !model.busy && model.errorRelativePath != nil }
        let id = try XCTUnwrap(model.failedFinderRequests.first?.id)
        model.analyze(root.appendingPathComponent("missing"))
        XCTAssertNil(model.errorRelativePath)
        try await until { !model.busy && model.error != nil }
        let error = model.error
        XCTAssertTrue(model.dismissFailedFinderRequest(id: id))
        XCTAssertEqual(model.error, error)
        XCTAssertNil(model.errorRelativePath)
    }
}
