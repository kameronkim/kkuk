import Foundation
import Darwin
import XCTest
import KkukTestSupport
@testable import KkukCore

extension CompressionTests {
    func testRejectsSourceChangesAndCleansTemporaryFiles() throws {
        let engine = try requireEngineURL()
        let folder = try fixture()
        let snapshot = try InputScanner.scan(folder)
        let job = ArchiveJob(engine: engine)
        let output = snapshot.input.appendingPathExtension("7z")
        XCTAssertThrowsError(try job.executeBesideInput(snapshot: snapshot, preset: preset(snapshot)) { stage, _ in
            if stage == .checkingContents { writeFixture(Data("new".utf8), to: folder.appendingPathComponent("added.txt")) }
        }) { error in
            guard case KkukError.sourceChanged = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".kkuk-") })
    }

    func testSingleFileMutationRejectsResultAndCleansTemporaryFiles() throws {
        let engine = try requireEngineURL()
        let input = root.appendingPathComponent("source.txt")
        try Data("original".utf8).write(to: input)
        let snapshot = try InputScanner.scan(input)
        let output = root.appendingPathComponent("source.txt.7z")
        XCTAssertThrowsError(try ArchiveJob(engine: engine).executeBesideInput(snapshot: snapshot, preset: preset(snapshot)) { stage, _ in
            if stage == .checkingContents { writeFixture(Data("changed contents".utf8), to: input) }
        }) { error in
            guard case KkukError.sourceChanged = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".kkuk-") })
    }

    func testUnreadableInputAndUnwritableOutputPreserveSource() throws {
        let engine = try requireEngineURL()
        let input = root.appendingPathComponent("protected.bin")
        let bytes = Data("original".utf8)
        try bytes.write(to: input)
        let snapshot = try InputScanner.scan(input)
        let output = snapshot.input.appendingPathExtension("7z")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: input.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: input.path) }
        XCTAssertThrowsError(try ArchiveJob(engine: engine).executeBesideInput(snapshot: snapshot, preset: preset(snapshot)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: input.path)
        let locked = root.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false)
        let lockedInput = locked.appendingPathComponent(input.lastPathComponent)
        try bytes.write(to: lockedInput)
        let lockedSnapshot = try InputScanner.scan(lockedInput)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }
        XCTAssertThrowsError(try ArchiveJob(engine: engine).executeBesideInput(snapshot: lockedSnapshot, preset: preset(lockedSnapshot)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: lockedInput.appendingPathExtension("7z").path))
        XCTAssertEqual(try Data(contentsOf: lockedInput), bytes)
        XCTAssertEqual(try Data(contentsOf: input), bytes)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".kkuk-") })
    }

    func testFullTestVolumeCleansTemporaryArchive() throws {
        let engine = try requireEngineURL()
        guard let path = ProcessInfo.processInfo.environment["KKUK_QA_VOLUME"] else { throw XCTSkip("isolated test volume required") }
        let volume = URL(fileURLWithPath: path)
        let input = volume.appendingPathComponent("kkuk-qa-" + UUID().uuidString + ".bin")
        defer { try? FileManager.default.removeItem(at: input) }
        var bytes = Data(count: 32 * 1_048_576)
        bytes.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
        try bytes.write(to: input)
        let snapshot = try InputScanner.scan(input)
        let output = input.appendingPathExtension("7z")
        XCTAssertThrowsError(try ArchiveJob(engine: engine).executeBesideInput(snapshot: snapshot, preset: preset(snapshot))) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteOutOfSpace)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: volume.path).contains { $0.hasPrefix(".kkuk-") })
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: input.path)[.size] as? NSNumber, NSNumber(value: snapshot.totalBytes))
        XCTAssertEqual(try Data(contentsOf: input), bytes)
    }

    func testSameSizeContentChangeWithRestoredModificationTimeRejectsArchive() throws {
        let (before, after) = try checkSourceChangeWithRestoredTime(options: [])
        XCTAssertEqual(before.fileID, after.fileID)
        XCTAssertTrue(before.changedSeconds != after.changedSeconds || before.changedNanoseconds != after.changedNanoseconds)
    }

    func testFileReplacementWithSameSizeAndModificationTimeRejectsArchive() throws {
        let (before, after) = try checkSourceChangeWithRestoredTime(options: .atomic)
        XCTAssertNotEqual(before.fileID, after.fileID)
    }

    private func checkSourceChangeWithRestoredTime(options: Data.WritingOptions) throws -> (InputEntry, InputEntry) {
        let engine = try requireEngineURL()
        let input = root.appendingPathComponent("restored-mtime.txt")
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        let replacement = Data("BBBBBBBB".utf8)
        try Data("AAAAAAAA".utf8).write(to: input)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: input.path)
        let snapshot = try InputScanner.scan(input)
        let output = snapshot.input.appendingPathExtension("7z")
        XCTAssertThrowsError(try ArchiveJob(engine: engine).executeBesideInput(snapshot: snapshot, preset: preset(snapshot)) { stage, _ in
            guard stage == .checkingContents else { return }
            do {
                try replacement.write(to: input, options: options)
                try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: input.path)
            } catch {
                XCTFail("Could not change source: \(error)")
            }
        }) { error in
            guard case KkukError.sourceChanged = error else { return XCTFail("Unexpected error: \(error)") }
        }
        let before = try XCTUnwrap(snapshot.entries.first)
        let after = try XCTUnwrap(InputScanner.scan(input).entries.first)
        XCTAssertEqual(before.size, after.size)
        XCTAssertEqual(before.modified, after.modified)
        XCTAssertEqual(try Data(contentsOf: input), replacement)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".kkuk-") })
        return (before, after)
    }

    func hasACLEntries(_ url: URL) throws -> Bool {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(descriptor) }
        guard let acl = acl_get_fd(descriptor) else {
            let code = errno
            if code == ENOENT || code == ENOATTR || code == ENOTSUP { return false }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        return acl_get_entry(acl, Int32(ACL_FIRST_ENTRY.rawValue), &entry) == 0
    }

    private func checkPrivateTemporaryDirectory() {
        do {
            let folders = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix(".kkuk-") }
            XCTAssertEqual(folders.count, 1)
            for folder in folders {
                XCTAssertEqual(try permissions(of: folder), 0o700)
                XCTAssertFalse(try hasACLEntries(folder))
            }
        } catch {
            XCTFail("Could not inspect temporary directory: \(error)")
        }
    }

    func permissions(of url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue
    }

    func testArchiveIsPrivateBeforePublicationAndSourcePermissionsAreKept() throws {
        let input = root.appendingPathComponent("private.txt")
        let bytes = Data("private fixture".utf8)
        try bytes.write(to: input)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: input.path)
        let snapshot = try InputScanner.scan(input)
        let executable = try requireEngineURL()
        let result = try ArchiveJob(engine: executable).executeBesideInput(snapshot: snapshot, preset: preset(snapshot)) { stage, _ in
            if stage == .compressing { self.checkPrivateTemporaryDirectory() }
        }
        XCTAssertEqual(try permissions(of: result.url), 0o600)
        XCTAssertFalse(try hasACLEntries(result.url))
        XCTAssertEqual(try InputScanner.scan(input).entries, snapshot.entries)
        XCTAssertEqual(try permissions(of: input), 0o600)
        let restored = root.appendingPathComponent("private-restored")
        _ = try ProcessRunner().runCaptured(executable: executable, arguments: ["x", "-y", "-o\(restored.path)", "--", result.url.path])
        XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent(input.lastPathComponent)), bytes)
    }

    func testPrivateFolderAllowsOnlyTrustedUserWriteACLs() throws {
        let engine = try requireEngineURL()
        let input = root.appendingPathComponent("source.txt")
        try Data("original".utf8).write(to: input)
        let snapshot = try InputScanner.scan(input)
        for user in [NSUserName(), "root"] {
            _ = try ProcessRunner().runCaptured(executable: URL(fileURLWithPath: "/bin/chmod"),
                arguments: ["+a", "user:" + user + " allow add_file,delete_child", root.path])
            let result = try ArchiveJob(engine: engine).executeBesideInput(snapshot: snapshot, preset: preset(snapshot))
            XCTAssertGreaterThan(result.archiveBytes, 0)
            XCTAssertEqual(try Data(contentsOf: input), Data("original".utf8))
            _ = try ProcessRunner().runCaptured(executable: URL(fileURLWithPath: "/bin/chmod"), arguments: ["-N", root.path])
        }
        _ = try ProcessRunner().runCaptured(executable: URL(fileURLWithPath: "/bin/chmod"),
            arguments: ["+a", "user:nobody allow add_file,delete_child", root.path])
        XCTAssertThrowsError(try ArchiveJob(engine: engine).executeBesideInput(snapshot: snapshot, preset: preset(snapshot))) { error in
            guard case KkukError.unsafeDestination = error else { return XCTFail("Unexpected error: \(error)") }
        }
        _ = try ProcessRunner().runCaptured(executable: URL(fileURLWithPath: "/bin/chmod"), arguments: ["-N", root.path])
    }

    func testSharedWritePermissionsRejectDestinationBeforeEngineStarts() throws {
        let engine = root.appendingPathComponent("missing-engine")
        let input = root.appendingPathComponent("source.txt")
        try Data("original".utf8).write(to: input)
        let snapshot = try InputScanner.scan(input)
        for acl in [false, true] {
            if acl {
                _ = try ProcessRunner().runCaptured(executable: URL(fileURLWithPath: "/bin/chmod"),
                    arguments: ["+a", "everyone allow add_file,delete_child", root.path])
            } else {
                try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: root.path)
            }
            XCTAssertThrowsError(try ArchiveJob(engine: engine).executeBesideInput(snapshot: snapshot, preset: preset(snapshot))) { error in
                guard case KkukError.unsafeDestination = error else { return XCTFail("Unexpected error: \(error)") }
            }
            XCTAssertEqual(try Data(contentsOf: input), Data("original".utf8))
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".kkuk-") })
            _ = try ProcessRunner().runCaptured(executable: URL(fileURLWithPath: "/bin/chmod"), arguments: ["-N", root.path])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        }
    }

    func testMovedParentAbortsAndCleansThroughPinnedDirectory() throws {
        let engine = try requireEngineURL()
        let input = root.appendingPathComponent("source.txt")
        try Data("original".utf8).write(to: input)
        let snapshot = try InputScanner.scan(input)
        let held = root.appendingPathExtension("held")
        var changed = false
        defer {
            if changed {
                try? FileManager.default.removeItem(at: root)
                try? FileManager.default.moveItem(at: held, to: root)
            }
        }
        XCTAssertThrowsError(try ArchiveJob(engine: engine).executeBesideInput(snapshot: snapshot, preset: preset(snapshot)) { stage, _ in
            guard stage == .verifying, !changed else { return }
            do {
                try FileManager.default.moveItem(at: self.root, to: held)
                changed = true
                try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: false)
                try Data("keep".utf8).write(to: self.root.appendingPathComponent("sentinel"))
            } catch {
                XCTFail("Could not replace parent directory: \(error)")
            }
        }) { error in
            guard case KkukError.sourceChanged = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertTrue(changed)
        XCTAssertEqual(try Data(contentsOf: held.appendingPathComponent("source.txt")), Data("original".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["sentinel"])
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: held.path).contains { $0.hasPrefix(".kkuk-") || $0.hasSuffix(".7z") })
    }

    func testArchiveDoesNotInheritSharedDirectoryACL() throws {
        let engine = try requireEngineURL()
        _ = try ProcessRunner().runCaptured(executable: URL(fileURLWithPath: "/bin/chmod"),
            arguments: ["+a", "everyone allow read,readattr,readextattr,readsecurity,file_inherit,directory_inherit", root.path])
        XCTAssertTrue(try hasACLEntries(root))
        let input = root.appendingPathComponent("shared-parent.txt")
        try Data("private source".utf8).write(to: input)
        XCTAssertTrue(try hasACLEntries(input))
        _ = try ProcessRunner().runCaptured(executable: URL(fileURLWithPath: "/bin/chmod"), arguments: ["-N", input.path])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: input.path)
        let snapshot = try InputScanner.scan(input)
        let result = try ArchiveJob(engine: engine).executeBesideInput(snapshot: snapshot, preset: preset(snapshot)) { stage, _ in
            if stage == .compressing { self.checkPrivateTemporaryDirectory() }
        }
        XCTAssertEqual(try permissions(of: result.url), 0o600)
        XCTAssertFalse(try hasACLEntries(result.url))
        XCTAssertTrue(try hasACLEntries(root))
        XCTAssertFalse(try hasACLEntries(input))
        XCTAssertEqual(try InputScanner.scan(input).entries, snapshot.entries)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".kkuk-") })
    }
}
