import Foundation

public enum ArchiveStage: Equatable, Sendable { case compressing, verifying, checkingContents, finished }

public struct ArchiveProgress: Equatable, Sendable {
    public let stage: ArchiveStage
    public let fraction: Double
}

public struct ArchiveResult: Sendable {
    public let url: URL
    public let originalBytes: UInt64
    public let archiveBytes: UInt64
    let plan: CompressionPlan

    public var hasBinaryGroup: Bool { plan.binaryGroup != nil }
    public var method: CompressionMethod { plan.method }
    public var dictionaryMiB: Int? { plan.dictionaryMiB }
}
