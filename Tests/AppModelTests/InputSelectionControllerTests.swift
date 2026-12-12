import AppKit
import UniformTypeIdentifiers
import XCTest
@testable import Kkuk

final class InputSelectionControllerTests: XCTestCase {
    func testDecoderAcceptsOnlyLocalFileURLs() {
        let file = URL(fileURLWithPath: "/tmp/한글 [*].txt")
        XCTAssertEqual(InputSelectionController.fileURL(from: file as NSURL), file)
        XCTAssertEqual(InputSelectionController.fileURL(from: file.dataRepresentation as NSData), file)
        XCTAssertNil(InputSelectionController.fileURL(from: URL(string: "https://example.com/a")! as NSURL))
        XCTAssertNil(InputSelectionController.fileURL(from: "unexpected" as NSString))
        XCTAssertNil(InputSelectionController.fileURL(from: nil))
    }
    @MainActor
    func testInvalidatedDropNeverDeliversInput() async {
        let controller = InputSelectionController()
        let delivered = expectation(description: "stale input")
        delivered.isInverted = true
        let file = URL(fileURLWithPath: "/tmp/a")
        let provider = NSItemProvider(item: file.dataRepresentation as NSData, typeIdentifier: UTType.fileURL.identifier)
        controller.load(provider) { _ in delivered.fulfill() }
        controller.invalidatePendingDrop()
        await fulfillment(of: [delivered], timeout: 0.2)
    }
    @MainActor
    func testNewDropSupersedesEarlierResponse() async {
        let controller = InputSelectionController()
        let stale = expectation(description: "superseded input")
        stale.isInverted = true
        let current = expectation(description: "current input")
        let a = URL(fileURLWithPath: "/tmp/a")
        let b = URL(fileURLWithPath: "/tmp/b")
        controller.load(NSItemProvider(item: a.dataRepresentation as NSData, typeIdentifier: UTType.fileURL.identifier)) { _ in stale.fulfill() }
        controller.load(NSItemProvider(item: b.dataRepresentation as NSData, typeIdentifier: UTType.fileURL.identifier)) {
            XCTAssertEqual($0, b)
            current.fulfill()
        }
        await fulfillment(of: [stale, current], timeout: 1)
    }
}
