import Foundation
import Darwin

// Generate names only. ArchiveJob publishes with RENAME_EXCL and asks for another name on EEXIST.
struct ArchiveDestination {
    private let folder: URL
    private let base: String
    private let nameLimit: Int
    private var number = 0

    init(snapshot: InputSnapshot, nameLimit: Int) {
        folder = snapshot.input.deletingLastPathComponent()
        let name = snapshot.inputs.count == 1 ? snapshot.input.lastPathComponent : folder.lastPathComponent
        // A parent used for multiple selections was never checked as an input name.
        if snapshot.inputs.count == 1 && name == ArchiveFileName.finderIcon {
            base = "Icon"
        } else {
            base = name.isEmpty || !ArchiveFileName.fitsList(name) ? "Archive" : name
        }
        self.nameLimit = nameLimit
    }

    mutating func next() throws -> URL {
        // Shorten the original base again for each suffix, including changes in digit count.
        number += 1
        let suffix = number == 1 ? ".7z" : " (\(number)).7z"
        let budget = nameLimit - suffix.utf8.count
        guard budget > 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENAMETOOLONG)) }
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
        return folder.appendingPathComponent(stem + suffix)
    }
}
