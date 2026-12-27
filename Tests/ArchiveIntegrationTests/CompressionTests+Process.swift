import Foundation
import Darwin
import XCTest
import KkukTestSupport
@testable import KkukCore

extension CompressionTests {
    func testCancellationCleansOwnedTemporaryDirectory() throws {
        // Cancellation happens before the first engine invocation.
        let engine = URL(fileURLWithPath: "/usr/bin/false")
        let folder = try fixture()
        let snapshot = try InputScanner.scan(folder)
        let destination = snapshot.input.appendingPathExtension("7z")
        let job = ArchiveJob(engine: engine)
        XCTAssertThrowsError(try job.executeBesideInput(snapshot: snapshot, preset: preset(snapshot)) { stage, _ in
            if stage == .compressing { job.cancel() }
        }) { error in
            guard case KkukError.cancelled = error else { return XCTFail("Expected cancellation, got \(error)") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".kkuk-") })
    }

    func testRunningProcessCancellation() throws {
        let runner = ProcessRunner()
        let completed = expectation(description: "subprocess cancelled after startup")
        DispatchQueue.global().async {
            defer { completed.fulfill() }
            var started = false
            do {
                try runner.run(executable: URL(fileURLWithPath: "/bin/sh"),
                               arguments: ["-c", "printf ready; exec /bin/sleep 30"]) { _ in
                    started = true
                    runner.cancel()
                }
                XCTFail("Should have cancelled")
            } catch {
                guard case KkukError.cancelled = error else { return XCTFail("Expected cancellation: \(error)") }
                XCTAssertTrue(started)
            }
        }
        wait(for: [completed], timeout: 5)
    }

    func testUnresponsiveEngineCancellationForcesExitAndCleansArchive() throws {
        let input = root.appendingPathComponent("original.txt")
        let bytes = Data("source must remain unchanged".utf8)
        try bytes.write(to: input)
        let snapshot = try InputScanner.scan(input)
        let fakeEngine = root.appendingPathComponent("unresponsive-engine")
        let script = """
        #!/bin/sh
        for argument do
            case "$argument" in
                */result.7z) printf 'partial archive' > "$argument" ;;
            esac
        done
        trap '' INT TERM
        printf ' 10%%\n'
        exec /bin/sleep 12
        """
        try Data(script.utf8).write(to: fakeEngine)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeEngine.path)
        let job = ArchiveJob(engine: fakeEngine)
        let destination = snapshot.input.appendingPathExtension("7z")
        let clock = ContinuousClock()
        var cancellationStarted: ContinuousClock.Instant?
        var cancelledAfterLaunch = false
        XCTAssertThrowsError(try job.executeBesideInput(snapshot: snapshot, preset: preset(snapshot)) { stage, progress in
            if stage == .compressing, (progress ?? 0) > 0, !cancelledAfterLaunch {
                cancelledAfterLaunch = true
                cancellationStarted = clock.now
                job.cancel()
                job.cancel()
            }
        }) { error in
            guard case KkukError.cancelled = error else { return XCTFail("Expected cancellation: \(error)") }
        }
        XCTAssertTrue(cancelledAfterLaunch)
        // Measure cancellation escalation, excluding process startup and wall-clock changes.
        let cancellationTime = try XCTUnwrap(cancellationStarted).duration(to: clock.now)
        XCTAssertGreaterThanOrEqual(cancellationTime, .milliseconds(3500))
        XCTAssertLessThan(cancellationTime, .seconds(7))
        XCTAssertEqual(try InputScanner.scan(input).entries, snapshot.entries)
        XCTAssertEqual(try Data(contentsOf: input), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".kkuk-") })
    }

    func testCancellationDuringVerificationCleansResult() throws {
        let engine = try requireEngineURL()
        let snapshot = try InputScanner.scan(fixture())
        let output = snapshot.input.appendingPathExtension("7z")
        let job = ArchiveJob(engine: engine)
        XCTAssertThrowsError(try job.executeBesideInput(snapshot: snapshot, preset: preset(snapshot)) { stage, _ in
            if stage == .verifying { job.cancel() }
        }) { guard case KkukError.cancelled = $0 else { return XCTFail("\($0)") } }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".kkuk-") })
    }

    func testFailedAddDoesNotRetryOrPublishAfterClosingOutput() throws {
        let engine = root.appendingPathComponent("failed-engine")
        let script = """
        #!/bin/sh
        echo "$1" >> "$0.calls"
        # Closing the output pipe must not be mistaken for a successful exit.
        exec 1>&- 2>&-
        sleep 0.05
        exit 2
        """
        try script.write(to: engine, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: engine.path)
        let snapshot = try InputScanner.scan(fixture())
        let existing = snapshot.input.appendingPathExtension("7z")
        let sentinel = Data("existing archive".utf8)
        try sentinel.write(to: existing)
        let job = ArchiveJob(engine: engine)
        XCTAssertThrowsError(try job.executeBesideInput(snapshot: snapshot, preset: CompressionPreset(dictionaryMiB: 64))) {
            guard case KkukError.engineFailed(status: 2, details: _) = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
        XCTAssertEqual(try String(contentsOfFile: engine.path + ".calls", encoding: .utf8), "a\n")
        XCTAssertEqual(try Data(contentsOf: existing), sentinel)
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertEqual(names.filter { $0.hasSuffix(".7z") }, [existing.lastPathComponent])
        XCTAssertFalse(names.contains { $0.hasPrefix(".kkuk-") })
    }

    func testEngineFailureAndMissingEngineLeaveNoArchive() throws {
        let snapshot = try InputScanner.scan(fixture())
        for executable in [URL(fileURLWithPath: "/usr/bin/false"), root.appendingPathComponent("missing-engine")] {
            let output = snapshot.input.appendingPathExtension("7z")
            XCTAssertThrowsError(try ArchiveJob(engine: executable).executeBesideInput(snapshot: snapshot, preset: preset(snapshot))) { error in
                if executable.lastPathComponent == "false" {
                    guard case KkukError.engineFailed(status: 1, details: _) = error else { return XCTFail("Unexpected error: \(error)") }
                } else {
                    guard case KkukError.engineUnavailable = error else { return XCTFail("Unexpected error: \(error)") }
                }
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".kkuk-") })
        }
    }

    func testEngineEnvironmentDoesNotInheritAppVariables() throws {
        let keys = ["KKUK_REVIEW_SECRET", "PYTHONPATH", "DYLD_LIBRARY_PATH", "PATH"]
        let previous = Dictionary(uniqueKeysWithValues: keys.map { ($0, getenv($0).map { String(cString: $0) }) })
        defer {
            for key in keys {
                if let value = previous[key] ?? nil { setenv(key, value, 1) }
                else { unsetenv(key) }
            }
        }
        for key in keys { setenv(key, "kkuk-harmless-review-marker", 1) }
        let output = try ProcessRunner().runCaptured(executable: URL(fileURLWithPath: "/usr/bin/env"), arguments: [])
        XCTAssertFalse(output.contains("kkuk-harmless-review-marker"))
        let lines = Set(output.split(separator: "\n").map(String.init))
        XCTAssertEqual(lines.count, 5)
        XCTAssertTrue(lines.contains("LC_ALL=en_US.UTF-8"))
        XCTAssertTrue(lines.contains("LANG=en_US.UTF-8"))
        XCTAssertTrue(lines.contains("PATH=/usr/bin:/bin:/usr/sbin:/sbin"))
        XCTAssertTrue(lines.contains("HOME=" + NSHomeDirectory()))
        XCTAssertTrue(lines.contains("TMPDIR=" + FileManager.default.temporaryDirectory.path))
    }

    func testStreamedEngineOutputKeepsBoundedFailureDiagnostics() throws {
        var bytes = 0
        XCTAssertThrowsError(try ProcessRunner().run(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "/usr/bin/yes log | /usr/bin/head -c 2000000; printf diagnostic-tail; exit 2"]) { chunk in
                bytes += chunk.count
            }) { error in
                guard case KkukError.engineFailed(let status, let details) = error else {
                    return XCTFail("Unexpected error: \(error)")
                }
                XCTAssertEqual(status, 2)
                XCTAssertLessThanOrEqual(details.count, 1400)
                XCTAssertTrue(details.hasSuffix("diagnostic-tail"))
            }
        XCTAssertEqual(bytes, 2000015)
    }

    func testProcessOutputArrivesBeforeChildExit() throws {
        let marker = root.appendingPathComponent("progress-received")
        let script = """
        printf ' 10%%\n'
        attempts=0
        while [ ! -e "$1" ]; do
            attempts=$((attempts + 1))
            if [ "$attempts" -ge 50 ]; then exit 42; fi
            /bin/sleep 0.1
        done
        printf ' 20%%\n'
        """
        var parser = CompressionProgressParser()
        var received: [Double] = []
        let transcript = try ProcessRunner().runCaptured(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", script, "progress-test", marker.path]) { chunk in
            if let value = parser.consume(Data(chunk.utf8)) {
                received.append(value)
                if value == 0.1 { writeFixture(Data(), to: marker) }
            }
        }
        XCTAssertEqual(received, [0.1, 0.2])
        XCTAssertEqual(transcript, " 10%\n 20%\n")
    }
}
