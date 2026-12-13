import Foundation
import Darwin
import KkukCore
import KkukFinderSession

extension FinderCompressionRequest {
    var title: String {
        guard let first = inputs.first else { return L10n.text("Kkuk") }
        return inputCount == 1 ? first.lastPathComponent : L10n.format("%@ and %d more", first.lastPathComponent, inputCount - 1)
    }
}

/// Display formatting never mutates a task or exposes engine diagnostics.
enum TaskPresentation {
    static func userFacingError(_ failure: Error) -> String {
        // Keep engine transcripts, file paths and error codes out of the interface.
        if let error = failure as? KkukError {
            let key: String
            switch error {
            case .inputMissing: key = "Choose a file or folder to compress."
            case .differentInputLocations: key = "Choose items in the same folder."
            case .systemRoot: key = "Choose a file or folder instead of the system root."
            case .unsupportedFileName: key = "Rename files containing line breaks, then choose the input again."
            case .unsupportedInput: key = "Choose a regular file or folder."
            case .unsupportedEntry: key = "This folder contains an unsupported item."
            case .engineUnavailable: key = "Reinstall the app, then try again."
            case .unsafeDestination: key = "Move the source to a private folder, then try again."
            case .insufficientMemory: key = "Close other apps, then try again."
            case .sourceChanged: key = "Finish making changes to the source, then compress again."
            case .archiveContentsMismatch: key = "Choose the source again, then compress."
            case .engineFailed: key = "Check the source and destination, then try again."
            case .cancelled: key = "Canceled"
            }
            return L10n.text(key)
        }
        let error = failure as NSError
        if error.domain == NSPOSIXErrorDomain {
            switch Int32(error.code) {
            case ENOSPC, EDQUOT: return L10n.text("Free up disk space, then try again.")
            case EACCES, EPERM: return L10n.text("Check access permissions for the source and destination.")
            case ENOENT, ENOTDIR: return L10n.text("Choose the source file or folder again.")
            default: break
            }
        }
        if error.domain == NSCocoaErrorDomain {
            switch CocoaError.Code(rawValue: error.code) {
            case .fileWriteOutOfSpace: return L10n.text("Free up disk space, then try again.")
            case .fileReadNoPermission, .fileWriteNoPermission: return L10n.text("Check access permissions for the source and destination.")
            case .fileNoSuchFile, .fileReadNoSuchFile: return L10n.text("Choose the source file or folder again.")
            default: break
            }
        }
        return L10n.text("Check the source and destination, then try again.")
    }
    static func unsupportedItemPath(_ failure: Error) -> String? {
        guard let error = failure as? KkukError,
              case .unsupportedEntry(let path) = error else { return nil }
        // Only scanner-provided relative item names are eligible for details.
        // Never fall back to localizedDescription or an engine transcript.
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return path
    }
    static func bytes(_ value: UInt64) -> String {
        if value < 1_000 { return exactBytes(value) }
        return ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .file)
    }

    static func exactBytes(_ value: UInt64) -> String {
        "\(value.formatted()) B"
    }

    static func sizes(from original: UInt64, to archive: UInt64) -> String {
        let before = bytes(original), after = bytes(archive)
        // Rounding both sides to the same label can hide a real change.
        if before == after && original != archive {
            return "\(exactBytes(original)) → \(exactBytes(archive))"
        }
        return "\(before) → \(after)"
    }

    static func change(from original: UInt64, to archive: UInt64, exact: Bool = false) -> String {
        if original == 0 { return L10n.text("Empty input") }
        if original == archive { return L10n.text("Unchanged size") }
        if archive > original { return L10n.format("%@ larger", bytes(archive - original)) }
        let saved = original - archive
        let amount = L10n.format("%@ saved", exact ? exactBytes(saved) : bytes(saved))
        let percent = Double(saved) / Double(original) * 100
        // Never round a real saving to 0.0% or a nonempty archive to 100.0%.
        if percent < 0.05 || percent >= 99.95 { return amount }
        return amount + " · " + L10n.format("%.1f%% smaller", percent)
    }

    static func status(for event: ArchiveProgress) -> String {
        let label: String
        switch event.stage {
        case .compressing:
            label = L10n.text(event.total > 1 ? "Comparing methods" : "Compressing")
        case .verifying: label = L10n.text("Verifying archive")
        case .checkingContents: label = L10n.text("Checking archive contents")
        case .finished: return L10n.text("Compression and verification complete")
        }
        return event.total > 1 ? "\(label) · \(event.attempt)/\(event.total)" : label
    }

    static func methodName(_ method: ArchiveMethod) -> String {
        switch method {
        case .lzma2: return "LZMA2"
        case .lzma2LC4: return "LZMA2 · lc=4"
        case .ppmd16: return "PPMd 16"
        case .mixed: return L10n.text("Mixed compression")
        }
    }
}
