import Foundation

// Both passes use the same roots and socket exclusions. The first pass
// defers non-text data. The second adds only missing entries to that archive.
struct ArchiveSelection {
    let temporary: URL
    let descriptor: Int32
    private let solidBytes: UInt64
    private var options: [String] = []
    private let direct: [String]

    init(snapshot: InputSnapshot, temporary: URL, descriptor: Int32) throws {
        self.temporary = temporary
        self.descriptor = descriptor
        solidBytes = snapshot.totalBytes + 1_073_741_824
        // Preserve the filesystem spelling. Finder's Icon followed by CR cannot
        // go through a line-delimited list, so pass that one root after "--".
        // A leading combining mark in a child name can join "/" into one Character.
        let roots = snapshot.entries.filter { !$0.path.unicodeScalars.contains("/") }.map { "./" + $0.path }
        direct = roots.filter { !ArchiveFileName.fitsList($0) }
        if !snapshot.excludedPaths.isEmpty {
            options.append("-x@" + (try list(snapshot.excludedPaths, name: "excluded-paths.txt")))
        }
        let listed = roots.filter(ArchiveFileName.fitsList)
        if !listed.isEmpty {
            options.append("-i@" + (try list(listed, name: "selected-paths.txt")))
        }
    }

    private func list(_ paths: [String], name: String) throws -> String {
        // Outer quotes preserve literal quotes and leading/trailing spaces.
        let contents = paths.map { "\"" + $0 + "\"\n" }.joined()
        try ArchiveFileAccess.writePrivateList(contents, directoryDescriptor: descriptor, name: name)
        return temporary.appendingPathComponent(name).path
    }

    func arguments(for trial: CompressionTrial, archive: URL, updating: Bool) throws -> [String] {
        let textPass = trial.deferredFiles != nil && !updating
        let method = textPass ? CompressionMethod.ppmd16 : trial.method
        var args = ["a", "-t7z"] + method.arguments(for: trial.preset) + [
            "-ms=\(solidBytes)b", "-mmt=2", "-mqs=on", "-sse", "-snl", "-ssp", "-spd",
            "-sccUTF-8", "-scsUTF-8", "-bb0", "-bsp1", "-y"
        ] + options
        if updating {
            // Encode only files absent from the archive (r2). Copy all existing
            // entries unchanged (1). Replacing a shared link or Finder icon
            // would otherwise recompress its entire solid PPMd block as LZMA2.
            args.append("-up1q1r2x1y1z1w1")
        } else if let deferred = trial.deferredFiles {
            let path = try list(deferred.paths, name: archive.lastPathComponent + ".deferred.txt")
            args.append("-x@" + path)
        }
        return args + ["--", archive.path] + direct
    }
}
