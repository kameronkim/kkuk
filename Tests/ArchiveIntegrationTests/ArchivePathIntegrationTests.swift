import Foundation
import Darwin
import XCTest
@testable import KkukCore

/// Real engine tests: the wrapper only copies input lists/argv, then execs 7zz unchanged.
final class ArchivePathIntegrationTests: XCTestCase {
    private var root: URL!
    private var source: URL!
    private var capture: URL!
    private var engine: URL!
    override func setUpWithError() throws {
        guard let path = ProcessInfo.processInfo.environment["KKUK_7ZZ_PATH"],
              FileManager.default.isExecutableFile(atPath: path) else {
            throw NSError(domain: "ArchivePathTests", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "Set KKUK_7ZZ_PATH to 7zz 26.03; run bash Scripts/test.sh core-integration."])
        }
        engine = URL(fileURLWithPath: path)
        root = FileManager.default.temporaryDirectory.appendingPathComponent("kkuk-path-engine-\(UUID())")
        source = root.appendingPathComponent("inputs")
        capture = root.appendingPathComponent("capture")
        for url in [source!, capture!] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    }
    override func tearDownWithError() throws {
        if let root { try FileManager.default.removeItem(at: root) }
    }
    private func bytes<S: Sequence>(_ paths: S) -> Set<Data> where S.Element == String {
        Set(paths.map { Data($0.utf8) })
    }
    private func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    private func file(_ parent: URL, _ name: String) throws -> URL {
        let path = parent.path + "/" + name
        let descriptor = path.withCString { Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL, 0o600) }
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: Data(("payload: " + name).utf8)); try handle.close()
        return parent.appendingPathComponent(name)
    }
    private var names: [String] {
        [" space at both ends ", "'single' \"double\".txt", "한글.txt", "cafe\u{301}.txt", "é-NFC.txt",
         "한글-NFD.txt", "👩🏽‍💻🗜️.txt", String(repeating: "x", count: 240), "Icon\r",
         "-leading-option.txt", "@list.txt", "literal[*?].txt"]
    }
    private func wrapper() throws -> URL {
        let script = root.appendingPathComponent("capture-engine")
        let text = """
        #!/bin/sh
        set -eu
        if [ "$1" = a ] && [ "$3" = "-m0=lzma2" ]; then
          printf '%s\\0' "$@" > \(quote(capture.appendingPathComponent("argv").path))
          for arg in "$@"; do
            case "$arg" in
              -i@*) /bin/cp "${arg#-i@}" \(quote(capture.appendingPathComponent("selected").path)) ;;
              -x@*) /bin/cp "${arg#-x@}" \(quote(capture.appendingPathComponent("excluded").path)) ;;
            esac
          done
        fi
        exec \(quote(engine.path)) "$@"
        """
        try text.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        return script
    }
    /// Directory names come from readdir-backed Foundation enumeration, not URL labels.
    private func diskPaths(_ parent: URL, prefix: String = "") throws -> [String] {
        var paths: [String] = []
        for name in try FileManager.default.contentsOfDirectory(atPath: parent.path) {
            let path = prefix + name
            paths.append(path)
            let child = parent.appendingPathComponent(name)
            let attrs = try FileManager.default.attributesOfItem(atPath: child.path)
            if attrs[.type] as? FileAttributeType == .typeDirectory {
                paths += try diskPaths(child, prefix: path + "/")
            }
        }
        return paths
    }
    private func verify(_ selections: [URL], expected: [String], budget: UInt64 = MemoryBudget.current()) throws {
        // Capture actual bytes/targets before running; read-only source rescan is also built into ArchiveJob.
        let snapshot = try InputScanner.scanInputs(selections)
        XCTAssertEqual(bytes(snapshot.entries.map(\.path)), bytes(expected))
        var payloads: [String: Data] = [:]
        var targets: [String: String] = [:]
        for entry in snapshot.entries where !entry.isDirectory {
            if let target = entry.linkTarget { targets[entry.path] = target }
            else { payloads[entry.path] = try Data(contentsOf: source.appendingPathComponent(entry.path)) }
        }
        let preset = CompressionPreset.select(inputBytes: snapshot.totalBytes, memoryBudgetBytes: budget)
        let result = try ArchiveJob(engine: wrapper()).executeBesideInput(snapshot: snapshot, preset: preset)
        let argvData = try Data(contentsOf: capture.appendingPathComponent("argv"))
        let args = argvData.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        XCTAssertEqual(args.filter { $0.hasPrefix("-md=") }, ["-md=\(preset.dictionaryMiB)m"])
        XCTAssertTrue(args.contains("-spd")); XCTAssertTrue(args.contains("-snl"))
        // The selection list contains roots, not every descendant. Expansion must equal the snapshot.
        let roots = snapshot.entries.filter { !$0.path.contains("/") }.map(\.path)
        let listed = roots.filter { !$0.contains("\r") }
        let listURL = capture.appendingPathComponent("selected")
        if listed.isEmpty { XCTAssertFalse(FileManager.default.fileExists(atPath: listURL.path)) }
        else {
            let actual = try Data(contentsOf: listURL)
            let expectedList = listed.map { "\"./" + $0 + "\"\n" }.joined()
            XCTAssertEqual(actual, Data(expectedList.utf8))
        }
        let direct = Array(args.drop { $0 != "--" }.dropFirst(2))
        XCTAssertEqual(bytes(direct), bytes(roots.filter { $0.contains("\r") }.map { "./" + $0 }))
        XCTAssertEqual(bytes(expected.filter { path in roots.contains { path == $0 || path.hasPrefix($0 + "/") } }), bytes(expected))
        if !snapshot.excludedPaths.isEmpty {
            let excluded = try Data(contentsOf: capture.appendingPathComponent("excluded"))
            XCTAssertEqual(excluded, Data(snapshot.excludedPaths.map { "\"" + $0 + "\"\n" }.joined().utf8))
        }
        var listing = Data()
        try ProcessRunner().run(executable: engine, arguments: ["l", "-slt", "-ba", "-spd", "-sccUTF-8", "--", result.url.path]) { listing.append($0) }
        // Independent line decoder, then compare production's streaming parser too.
        let actual = listing.split(separator: 10).compactMap { line -> Data? in
            let prefix = Data("Path = ".utf8)
            return line.starts(with: prefix) ? Data(line.dropFirst(prefix.count)) : nil
        }
        XCTAssertEqual(actual.count, expected.count)
        XCTAssertEqual(Set(actual), bytes(expected))
        var parser = ArchivePathParser()
        for byte in listing { parser.consume(Data([byte])) }
        XCTAssertEqual(bytes(parser.finish()), Set(actual))
        let extracted = root.appendingPathComponent("extract-\(UUID())")
        try ProcessRunner().run(executable: engine, arguments: ["x", "-y", "-snl", "-spd", "-sccUTF-8", "-o" + extracted.path, "--", result.url.path])
        XCTAssertEqual(bytes(try diskPaths(extracted)), bytes(expected))
        for (path, payload) in payloads {
            XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent(path)), payload)
            XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent(path)), payload)
        }
        for (path, target) in targets {
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: extracted.appendingPathComponent(path).path), target)
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: source.appendingPathComponent(path).path), target)
        }
        XCTAssertEqual(try InputScanner.scanInputs(selections).entries, snapshot.entries)
    }
    func testLowMemoryDictionariesReachEngineAndRestoreContents() throws {
        let input = try file(source, "low-memory.txt")
        for budget: UInt64 in [320, 512] {
            try verify([input], expected: [input.lastPathComponent], budget: budget * 1_048_576)
        }
    }

    func testEachSpecialNameAsSingleSelection() throws {
        for name in names {
            let url = try file(source, name)
            let onDisk = try FileManager.default.contentsOfDirectory(atPath: source.path).first { $0 == name }
            XCTAssertEqual(Data(try XCTUnwrap(onDisk).utf8), Data(name.utf8))
            try verify([url], expected: [try XCTUnwrap(onDisk)])
            try FileManager.default.removeItem(at: url)
            // Results stay outside selection and never become input to later runs.
            for captured in try FileManager.default.contentsOfDirectory(atPath: capture.path) {
                try FileManager.default.removeItem(at: capture.appendingPathComponent(captured))
            }
        }
    }
    func testNestedFolderAndSymbolicLinks() throws {
        let folder = source.appendingPathComponent(" '중첩 폴더' ")
        let nested = folder.appendingPathComponent("하위 🗂️")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        for name in names { _ = try file(nested, name) }
        try FileManager.default.createDirectory(at: nested.appendingPathComponent("empty"), withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: nested.appendingPathComponent("relative link").path, withDestinationPath: "한글.txt")
        try FileManager.default.createSymbolicLink(atPath: nested.appendingPathComponent("dangling link").path, withDestinationPath: "not-present")
        let disk = try diskPaths(source)
        try verify([folder], expected: disk)
    }
    func testMultipleFilesAndFolderSelectionDoesNotIncludeSibling() throws {
        var selections: [URL] = []
        for name in names { selections.append(try file(source, name)) }
        let folder = source.appendingPathComponent("selected folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        _ = try file(folder, "nested 한글.txt")
        let link = source.appendingPathComponent("selected symlink")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "selected folder")
        selections += [folder, link]
        let expected = try diskPaths(source)
        _ = try file(source, "not selected.txt")
        try verify(selections, expected: expected)
    }
}
