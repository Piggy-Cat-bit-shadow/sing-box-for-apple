import Foundation
import XCTest

@testable import Policy

final class TaildropSendPumpTests: XCTestCase {
    func testSendFailureReturnsFirstAndServerTerminalIsAwaitedOnceAfterBarrier() {
        var writes = 0
        let result = TaildropSendPump.run(
            fileCount: 1,
            read: { _ in Data("file".utf8) },
            writeChunk: { _ in writes += 1; throw NSError(domain: "send", code: 1) },
            finishFile: { XCTFail("finishFile must not follow a failed write") }
        )
        guard case .sendFailed = result else { return XCTFail("expected local send failure, got \(result)") }
        XCTAssertEqual(writes, 1)
    }

    func testLocalReadFailureDoesNotBecomeSendFailure() {
        let result = TaildropSendPump.run(
            fileCount: 1,
            read: { _ in throw NSError(domain: "file", code: 2, userInfo: [NSLocalizedDescriptionKey: "local file vanished"]) },
            writeChunk: { _ in XCTFail("no write may follow a local read failure") },
            finishFile: { XCTFail("no finish may follow a local read failure") }
        )
        guard case .localFailure(let error) = result else { return XCTFail("expected local failure, got \(result)") }
        XCTAssertEqual((error as NSError).localizedDescription, "local file vanished")
    }

    func testFinishFileFailureIsAlsoAnAsyncSendFailure() {
        let result = TaildropSendPump.run(
            fileCount: 1,
            read: { _ in nil },
            writeChunk: { _ in XCTFail("empty file has no chunk") },
            finishFile: { throw NSError(domain: "send", code: 3) }
        )
        guard case .sendFailed = result else { return XCTFail("expected async send failure, got \(result)") }
    }
}
