import Foundation
import Darwin

public enum ArchiveStage: Equatable, Sendable { case compressing, verifying, checkingContents, finished }
public struct ArchiveResult: Sendable {
    public let url: URL
    public let originalBytes: UInt64
    public let archiveBytes: UInt64
}

public final class ArchiveJob: Sendable {
    public let runner = ProcessRunner()
    public let engine: URL
    public init(engine: URL) { self.engine = engine }
    public func cancel() { runner.cancel() }
    private static func numberedDestination(_ destination: URL, number: Int, nameLimit: Int) throws -> URL {
        let suffix = (number == 1 ? "" : " (\(number))") + "." + destination.pathExtension
        let budget = nameLimit - suffix.utf8.count
        guard budget > 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENAMETOOLONG)) }
        let base = destination.deletingPathExtension().lastPathComponent
        var stem = ""
        var bytes = 0
        var units = 0
        // Honor both byte and UTF-16 limits conservatively across destination filesystems.
        // Keep whole characters, including composed characters and emoji, where possible.
        for character in base {
            let part = String(character)
            guard bytes + part.utf8.count <= budget, units + part.utf16.count <= budget else { break }
            stem += part
            bytes += part.utf8.count
            units += part.utf16.count
        }
        // One unusually long composed character may exceed the entire budget.
        // A scalar prefix still forms valid Unicode and guarantees progress on collisions.
        if stem.isEmpty {
            for scalar in base.unicodeScalars {
                let part = String(scalar)
                guard bytes + part.utf8.count <= budget, units + part.utf16.count <= budget else { break }
                stem += part
                bytes += part.utf8.count
                units += part.utf16.count
            }
        }
        if stem != base {
            while stem.count > 1 && (stem.hasSuffix(".") || stem.hasSuffix(" ")) { stem.removeLast() }
        }
        guard !stem.isEmpty else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENAMETOOLONG)) }
        return destination.deletingLastPathComponent().appendingPathComponent(stem + suffix)
    }
    public func executeBesideInput(snapshot: InputSnapshot, preset: CompressionPreset,
                                   progress: (ArchiveStage, Double?) -> Void = { _, _ in }) throws -> ArchiveResult {
        try executeBesideInput(snapshot: snapshot, preset: preset, method: nil, progress: progress)
    }

    // Benchmark trials use a fixed method and time exactly one archive.
    func executeBesideInput(snapshot: InputSnapshot, preset: CompressionPreset,
                            method: CompressionMethod?, progress: (ArchiveStage, Double?) -> Void = { _, _ in },
                            onRescanStart: () -> Void = {}, onRescanEnd: () -> Void = {}) throws -> ArchiveResult {
        let parentURL = snapshot.input.deletingLastPathComponent()
        let base = snapshot.inputs.count == 1 ? snapshot.input.lastPathComponent : parentURL.lastPathComponent
        let destination = parentURL.appendingPathComponent((base.isEmpty ? "Archive" : base) + ".7z")
        let fm = FileManager.default
        let parent = try PinnedDestinationDirectory(destination.deletingLastPathComponent())
        let nameLimit = try ArchiveFileAccess.nameLimit(directoryDescriptor: parent.descriptor)
        let initialDestination = try Self.numberedDestination(destination, number: 1, nameLimit: nameLimit)
        guard fm.isExecutableFile(atPath: engine.path) else { throw KkukError.engineUnavailable }
        let primary = CompressionTrial(method: method ?? .lzma2, preset: preset)
        let budget = MemoryBudget.current()
        guard primary.requiredBudget <= budget else {
            throw KkukError.insufficientMemory
        }
        let temporaryName = ".kkuk-\(UUID().uuidString)"
        let temporary = parent.url.appendingPathComponent(temporaryName, isDirectory: true)
        guard mkdirat(parent.descriptor, temporaryName, 0o700) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let temporaryDescriptor = openat(parent.descriptor, temporaryName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard temporaryDescriptor >= 0 else {
            let code = errno
            _ = unlinkat(parent.descriptor, temporaryName, AT_REMOVEDIR)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        defer { parent.removeTemporary(temporaryDescriptor, name: temporaryName); close(temporaryDescriptor) }
        try ArchiveFileAccess.restrictAccess(descriptor: temporaryDescriptor, directory: true)
        try parent.verify()
        // Explicit solid limit covers this input; two threads avoid independent block parallelism.
        let solidBytes = max(snapshot.totalBytes + 1_073_741_824, 1_073_741_824)
        var exclusions: [String] = []
        if !snapshot.excludedPaths.isEmpty {
            // Keep the process argument count constant even for thousands of sockets.
            // Outer quotes preserve leading/trailing spaces and literal quotes in names.
            let list = temporary.appendingPathComponent("excluded-paths.txt")
            let contents = snapshot.excludedPaths.map { "\"" + $0 + "\"" }.joined(separator: "\n") + "\n"
            try ArchiveFileAccess.writePrivateList(contents, directoryDescriptor: temporaryDescriptor)
            exclusions = ["-x@" + list.path]
        }
        var inclusions: [String] = []
        // Root entries retain the filesystem spelling; URL components may normalize it.
        var selectionArguments = snapshot.entries.filter { !$0.path.contains("/") }.map { "./" + $0.path }
        if selectionArguments.contains(where: { !$0.contains("\r") }) {
            // A UTF-8 list preserves the on-disk Unicode spelling: Foundation can
            // normalize process arguments. It also avoids command-line size limits.
            // Icon\r cannot go through a line-delimited list. At most one exists
            // among selections in the same parent, so pass that name as an argument.
            let listedSelections = selectionArguments.filter { !$0.contains("\r") }
            let contents = listedSelections.map { "\"" + $0 + "\"" }.joined(separator: "\n") + "\n"
            try ArchiveFileAccess.writePrivateList(contents, directoryDescriptor: temporaryDescriptor, name: "selected-paths.txt")
            inclusions = ["-i@" + temporary.appendingPathComponent("selected-paths.txt").path]
            selectionArguments = selectionArguments.filter { $0.contains("\r") }
        }
        let alternatives = method == nil
            ? CompressionTrial.alternatives(for: snapshot, preset: preset, memoryBudgetBytes: budget) : []
        let count = 1 + alternatives.count
        let expectedPaths = snapshot.archivePaths

        func trial(_ settings: CompressionTrial, name: String, index: Int) throws -> ArchiveCandidate {
            let archive = temporary.appendingPathComponent(name)
            let args = ["a", "-t7z"] + settings.method.arguments(for: settings.preset) + [
                "-ms=\(solidBytes)b", "-mmt=2", "-mqs=on", "-sse", "-snl", "-ssp", "-spd",
                "-sccUTF-8", "-scsUTF-8", "-bb0", "-bsp1", "-y"
            ] + exclusions + inclusions + ["--", archive.path] + selectionArguments
            return try compressAndVerify(arguments: args, archive: archive, directory: temporaryDescriptor,
                                         parent: parent, expectedPaths: expectedPaths) { stage, value in
                progress(stage, value.map { (Double(index) + $0) / Double(count) })
            }
        }

        func checkSource() throws {
            try runner.checkCancellation()
            try parent.verify()
            onRescanStart()
            let current = try InputScanner.scanInputs(snapshot.inputs) { try self.runner.checkCancellation() }
            onRescanEnd()
            guard current.entries == snapshot.entries else { throw KkukError.sourceChanged }
        }

        // A failed baseline is a failed job. Only a verified, strictly smaller
        // optional trial may replace it. Keep at most two temporary archives.
        var best = try trial(primary, name: "result.7z", index: 0)
        try checkSource()
        for (index, alternative) in alternatives.enumerated() {
            try runner.checkCancellation()
            guard best.hasSpaceForTrial(in: temporaryDescriptor) else { break }
            guard alternative.requiredBudget <= MemoryBudget.current() else { continue }
            let name = "candidate-\(index).7z"
            var discard = name
            do {
                let candidate = try trial(alternative, name: name, index: index + 1)
                if candidate.size < best.size {
                    discard = best.name
                    best = candidate
                }
            } catch KkukError.engineFailed, KkukError.archiveContentsMismatch {
                // The optional encoder or its integrity/listing check failed.
                // Cancellation, source changes and destination errors stay fatal.
            }
            if unlinkat(temporaryDescriptor, discard, 0) != 0 && errno != ENOENT {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            try checkSource()
        }

        var finalURL = initialDestination
        var number = 1
        while true {
            try runner.checkCancellation()
            // Exclusive rename commits atomically without overwriting even a dangling symlink.
            try parent.verify()
            try best.verifyUnchanged(in: temporaryDescriptor)
            if renameatx_np(temporaryDescriptor, best.name, parent.descriptor, finalURL.lastPathComponent, UInt32(RENAME_EXCL)) == 0 { break }
            let code = errno
            guard code == EEXIST else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            }
            number += 1
            // Always shorten the original base again, reserving space for the full suffix.
            finalURL = try Self.numberedDestination(destination, number: number, nameLimit: nameLimit)
        }
        progress(.finished, 1)
        return ArchiveResult(url: finalURL, originalBytes: snapshot.totalBytes, archiveBytes: best.size)
    }

    private func compressAndVerify(arguments: [String], archive: URL, directory: Int32,
                                   parent: PinnedDestinationDirectory, expectedPaths: Set<String>,
                                   progress: (ArchiveStage, Double?) -> Void) throws -> ArchiveCandidate {
        progress(.compressing, 0)
        try parent.verify()
        var progressParser = CompressionProgressParser()
        try runner.run(executable: engine, arguments: arguments, directory: parent.url, output: { chunk in
            if let value = progressParser.consume(chunk) { progress(.compressing, value) }
        })
        let candidate = try ArchiveCandidate(directory: directory, name: archive.lastPathComponent)
        progress(.verifying, nil)
        try parent.verify()
        try runner.run(executable: engine, arguments: ["t", "-spd", "-sccUTF-8", "-bsp0", "--", archive.path])
        progress(.checkingContents, nil)
        try parent.verify()
        var pathParser = ArchivePathParser()
        try runner.run(executable: engine, arguments: ["l", "-slt", "-ba", "-spd", "-sccUTF-8", "--", archive.path],
                           output: { pathParser.consume($0) })
        let actualPaths = pathParser.finish()
        guard !pathParser.hasDuplicates, actualPaths == expectedPaths else {
            let missing = Array(expectedPaths.subtracting(actualPaths).sorted().prefix(3))
            let extra = Array(actualPaths.subtracting(expectedPaths).sorted().prefix(3))
            throw KkukError.archiveContentsMismatch(missing: missing, extra: extra)
        }
        try parent.verify()
        try candidate.verifyUnchanged(in: directory)
        return candidate
    }
}
