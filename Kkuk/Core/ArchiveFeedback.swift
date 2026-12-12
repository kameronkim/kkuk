import Foundation

public enum ArchiveStage: Equatable, Sendable { case compressing, verifying, checkingContents, finished }
public enum ArchiveMethod: Equatable, Sendable { case lzma2, lzma2LC4, ppmd16, mixed }

// One attempt produces one archive, even when it takes two passes.
public struct ArchiveProgress: Equatable, Sendable {
    public let stage: ArchiveStage
    public let fraction: Double
    public let attempt: Int
    public let total: Int
    public let method: ArchiveMethod
    public let dictionaryMiB: Int?
    public let bestBytes: UInt64?
}

public struct ArchiveTrialResult: Equatable, Sendable {
    public let method: ArchiveMethod
    public let dictionaryMiB: Int?
    public let archiveBytes: UInt64
}

public struct ArchiveResult: Sendable {
    public let url: URL
    public let originalBytes: UInt64
    // Only complete, verified archives appear here, in the order attempted.
    public let trials: [ArchiveTrialResult]
    public let selectedIndex: Int
    public var selected: ArchiveTrialResult { trials[selectedIndex] }
    public var archiveBytes: UInt64 { selected.archiveBytes }
}

extension CompressionTrial {
    var archiveMethod: ArchiveMethod {
        if deferredFiles != nil { return .mixed }
        switch method {
        case .lzma2: return .lzma2
        case .lzma2LC4: return .lzma2LC4
        case .ppmd16: return .ppmd16
        }
    }
    var dictionaryMiB: Int? { method == .ppmd16 ? nil : preset.dictionaryMiB }

    func result(bytes: UInt64) -> ArchiveTrialResult {
        ArchiveTrialResult(method: archiveMethod, dictionaryMiB: dictionaryMiB, archiveBytes: bytes)
    }
}
