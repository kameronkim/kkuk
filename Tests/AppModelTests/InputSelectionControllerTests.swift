import AppKit
import UniformTypeIdentifiers
import XCTest
@testable import Kkuk

final class InputSelectionControllerTests: XCTestCase {
    func testDecoderAcceptsOnlyLocalFileURLs() throws {
        let file = URL(fileURLWithPath: "/tmp/한글 [*].txt")
        XCTAssertEqual(InputSelectionController.fileURL(from: file as NSURL), file)
        XCTAssertEqual(InputSelectionController.fileURL(from: file.dataRepresentation as NSData), file)
        XCTAssertNil(InputSelectionController.fileURL(from: URL(string: "https://example.com/a")! as NSURL))
        for authority in ["example.invalid", "%FF", "user@localhost", "user:pass@", ":888", "localhost:123"] {
            let url = try XCTUnwrap(URL(string: "file://\(authority)/tmp/a"))
            XCTAssertNil(InputSelectionController.fileURL(from: url as NSURL), authority)
            XCTAssertNil(InputSelectionController.fileURL(from: url.dataRepresentation as NSData), authority)
        }
        let relative = try XCTUnwrap(URL(string: "file:relative.txt"))
        XCTAssertNil(InputSelectionController.fileURL(from: relative as NSURL))
        XCTAssertNil(InputSelectionController.fileURL(from: "unexpected" as NSString))
        XCTAssertNil(InputSelectionController.fileURL(from: nil))
    }
    @MainActor
    func testPendingDropBlocksCompressionOfPreviousSelection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("first.txt"), b = root.appendingPathComponent("next.txt")
        try Data([1]).write(to: a)
        try Data([2]).write(to: b)
        let model = AppModel()
        model.analyze(a)
        try await waitUntil { !model.busy }
        XCTAssertTrue(model.canStart)

        let provider = NSItemProvider(item: b.dataRepresentation as NSData, typeIdentifier: UTType.fileURL.identifier)
        XCTAssertTrue(model.loadDroppedInput([provider]))
        // The provider's response cannot reach the main actor until this turn ends.
        XCTAssertFalse(model.canStart)
        model.start()
        XCTAssertFalse(model.busy)
        try await waitUntil { !model.selectingInput && !model.busy }
        XCTAssertEqual(model.selectedInput, b.resolvingSymlinksInPath())
        XCTAssertTrue(model.canStart)
    }

    @MainActor
    func testFailedDropClearsPreviousSelection() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let model = AppModel()
        model.analyze(file)
        try await waitUntil { !model.busy }
        XCTAssertTrue(model.canStart)

        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { done in
            done(nil, CocoaError(.fileReadNoPermission))
            return nil
        }
        XCTAssertTrue(model.loadDroppedInput([provider]))
        XCTAssertFalse(model.canStart)
        try await waitUntil { !model.selectingInput }
        XCTAssertNil(model.selectedInput)
        XCTAssertNil(model.snapshot)
        XCTAssertEqual(model.error, L10n.text("Choose a file or folder to compress."))
        XCTAssertFalse(model.canStart)
        model.start()
        XCTAssertFalse(model.busy)
    }

    @MainActor
    func testMultiFileDropClearsSelectionAndInvalidatesPendingDrop() async throws {
        let model = AppModel()
        model.analyze(URL(fileURLWithPath: #filePath))
        try await waitUntil { !model.busy }
        XCTAssertTrue(model.canStart)
        let item = NSItemProvider()
        XCTAssertTrue(model.loadDroppedInput([item]))
        XCTAssertTrue(model.selectingInput)
        XCTAssertFalse(model.loadDroppedInput([item, NSItemProvider()]))
        XCTAssertFalse(model.selectingInput)
        XCTAssertNil(model.selectedInput)
        XCTAssertNil(model.snapshot)
        XCTAssertEqual(model.error, L10n.text("Choose a file or folder to compress."))
        XCTAssertFalse(model.canStart)
    }

    @MainActor
    func testInvalidatedDropNeverDeliversInput() async {
        let controller = InputSelectionController()
        let finish = controller.beginDrop { _ in XCTFail("Invalidated drop delivered a URL") }
        controller.invalidatePendingDrop()
        finish(URL(fileURLWithPath: "/tmp/a"))
        XCTAssertFalse(controller.isSelecting)
    }

    @MainActor
    func testNewDropSupersedesEarlierResponse() async {
        let controller = InputSelectionController()
        var received: [URL?] = []
        let stale = controller.beginDrop { received.append($0) }
        let current = controller.beginDrop { received.append($0) }
        let latest = URL(fileURLWithPath: "/tmp/b")
        stale(nil)
        stale(URL(fileURLWithPath: "/tmp/a"))
        XCTAssertTrue(controller.isSelecting)
        current(latest)
        XCTAssertEqual(received, [latest])
        XCTAssertFalse(controller.isSelecting)
    }
}
