import Combine
import Foundation
import XCTest
@testable import Kkuk
@testable import KkukCore

final class CompressionFeedbackTests: XCTestCase {
    func testOriginalAndDefaultSavingsUseTheirOwnDenominators() {
        let original = TaskPresentation.change(from: 454_312, to: 102_016)
        XCTAssertEqual(original, L10n.format("%@ saved", TaskPresentation.bytes(352_296))
                       + " · " + L10n.format("%.1f%% smaller", 77.5))
        let additional = TaskPresentation.change(from: 112_194, to: 102_016, exact: true)
        XCTAssertEqual(additional, L10n.format("%@ saved", TaskPresentation.exactBytes(10_178))
                       + " · " + L10n.format("%.1f%% smaller", 9.1))
    }

    func testTinyChangesAndEmptyInputsDoNotShowMisleadingPercentages() {
        XCTAssertEqual(TaskPresentation.change(from: 0, to: 96), L10n.text("Empty input"))
        XCTAssertEqual(TaskPresentation.change(from: 7, to: 7), L10n.text("Unchanged size"))
        XCTAssertEqual(TaskPresentation.change(from: 1_062_295, to: 1_062_568), L10n.format("%@ larger", "273 B"))
        XCTAssertEqual(TaskPresentation.change(from: 525_197, to: 525_178), L10n.format("%@ saved", "19 B"))
        XCTAssertFalse(TaskPresentation.change(from: 9_000_000, to: 1).contains("100.0%"))
        let before: UInt64 = 8_000_000_000
        XCTAssertEqual(TaskPresentation.sizes(from: before, to: before + 1),
                       TaskPresentation.exactBytes(before) + " → " + TaskPresentation.exactBytes(before + 1))
    }

    func testOnlyMultipleAttemptsHaveCountersAndComparisonLabels() {
        func label(_ stage: ArchiveStage, _ total: Int) -> String {
            TaskPresentation.status(for: ArchiveProgress(stage: stage, fraction: 0.2, attempt: 1,
                                                        total: total, method: .lzma2, dictionaryMiB: 64, bestBytes: nil))
        }
        XCTAssertEqual(label(.compressing, 1), L10n.text("Compressing"))
        XCTAssertEqual(label(.compressing, 4), L10n.text("Comparing methods") + " · 1/4")
        XCTAssertEqual(label(.verifying, 4), L10n.text("Verifying archive") + " · 1/4")
        XCTAssertEqual(label(.checkingContents, 1), L10n.text("Checking archive contents"))
        XCTAssertEqual(label(.finished, 4), L10n.text("Compression and verification complete"))
    }

    @MainActor
    func testQueuedJobDoesNotInheritThePreviousBestOrResult() async throws {
        let engine = try XCTUnwrap(ProcessInfo.processInfo.environment["KKUK_7ZZ_PATH"])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("notes.txt")
        let second = root.appendingPathComponent("image.png")
        try Data("source".utf8).write(to: first)
        try Data([1, 2, 3]).write(to: second)

        let model = AppModel(engine: URL(fileURLWithPath: engine))
        var updates: [ArchiveProgress] = []
        var results: [ArchiveResult] = []
        let observation = model.$feedback.compactMap { $0 }.sink { updates.append($0) }
        model.onTaskFinished = { [weak model] in
            XCTAssertNil(model?.progress)
            if let result = model?.result { results.append(result) }
        }
        XCTAssertTrue(model.enqueueFinderInputs([first]))
        XCTAssertTrue(model.enqueueFinderInputs([second]))
        let deadline = Date().addingTimeInterval(20)
        while model.busy && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        observation.cancel()
        XCTAssertNil(model.error)
        XCTAssertFalse(model.busy)
        XCTAssertEqual(results.map(\.trials.count), [3, 1])
        XCTAssertEqual(results.last?.url, model.result?.url)
        let segment = try XCTUnwrap(updates.firstIndex { $0.stage == .finished })
        XCTAssertTrue(updates[..<segment].contains { $0.bestBytes != nil })
        let next = updates.dropFirst(segment + 1)
        XCTAssertEqual(next.first?.fraction, 0)
        XCTAssertEqual(next.first?.total, 1)
        XCTAssertNil(next.first?.bestBytes)
        XCTAssertEqual(next.last?.stage, .finished)
        XCTAssertNil(model.feedback)
        model.analyze(first)
        XCTAssertNil(model.result)
        while model.busy && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(model.busy)
        XCTAssertNil(model.feedback)
    }
}
