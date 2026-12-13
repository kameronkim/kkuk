import Foundation
import Darwin
import XCTest
import KkukCore
@testable import Kkuk

final class TaskPresentationTests: XCTestCase {
    func testStorageFailuresUseTheDiskSpaceMessage() {
        let message = L10n.text("Free up disk space, then try again.")
        XCTAssertEqual(TaskPresentation.userFacingError(CocoaError(.fileWriteOutOfSpace)), message)
        for code in [ENOSPC, EDQUOT] {
            XCTAssertEqual(TaskPresentation.userFacingError(NSError(domain: NSPOSIXErrorDomain, code: Int(code))), message)
        }
    }

    func testPrivateDiagnosticsNeverReachErrorText() {
        let privateText = "/Users/private/secret.txt engine transcript 12345"
        let failures: [Error] = [
            KkukError.engineFailed(status: 12345, details: privateText),
            KkukError.unsupportedInput(privateText),
            NSError(domain: "unexpected", code: 12345, userInfo: [NSLocalizedDescriptionKey: privateText]),
            NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES), userInfo: [NSFilePathErrorKey: privateText])
        ]
        for failure in failures {
            let message = TaskPresentation.userFacingError(failure)
            XCTAssertFalse(message.isEmpty)
            XCTAssertFalse(message.contains("private"))
            XCTAssertFalse(message.contains("secret"))
            XCTAssertFalse(message.contains("12345"))
        }
    }
}
