import Foundation

struct ArchiveSelection {
    private let temporary: URL
    private let descriptor: Int32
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

    func arguments(for plan: CompressionPlan, archive: URL, updating: Bool) throws -> [String] {
        var groupOptions: [String] = []
        if let group = plan.binaryGroup {
            if updating {
                // Copy every existing block, even when a symlink or Finder icon
                // appears in both scans. Only disk-only entries (r2) are new.
                groupOptions = ["-up1q1r2x1y1z1w1"]
            } else {
                groupOptions = ["-x@" + (try list(group.paths, name: "binary-paths.txt"))]
            }
        }
        let method = updating ? CompressionMethod.lzma2 : plan.method
        return ["a", "-t7z"] + method.arguments(for: plan.preset) + [
            "-ms=\(solidBytes)b", "-mmt=2", "-mqs=on", "-sse", "-snl", "-ssp", "-spd",
            "-sccUTF-8", "-scsUTF-8", "-bb0", "-bsp1", "-y"
        ] + options + groupOptions + ["--", archive.path] + direct
    }
}
