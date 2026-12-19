import Foundation
import XCTest
@testable import Manager

final class TaildropSendManagerRaceTests: XCTestCase {
    @MainActor private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<1000 where !condition() {
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertTrue(condition())
    }

    @MainActor func testCancelBeforeRegistrationClosesTheLateSession() async throws {
        let stub = TaildropSendSession()
        TaildropSendSession.current = stub
        let manager = TaildropSendManager()
        let start = Task { try await manager.start(endpointTag: "ts", peerStableID: "peer", peerName: "peer", urls: []) }
        try await waitUntil { stub.hasEntered }
        guard let row = manager.sendingSessions.first else { return XCTFail("no row") }
        manager.cancel(sessionID: row.id)
        stub.release.signal()
        try await start.value
        XCTAssertEqual(stub.closeCount, 1, "a cancelled row must close its late session")
        XCTAssertTrue(manager.sendingSessions.isEmpty)
    }

    @MainActor func testServerTerminalBeforeRegistrationIsNotPublishedAndSpecificErrorAppearsOnce() async throws {
        let stub = TaildropSendSession()
        TaildropSendSession.current = stub
        let manager = TaildropSendManager()
        let start = Task { try await manager.start(endpointTag: "ts", peerStableID: "peer", peerName: "peer", urls: []) }
        try await waitUntil { stub.hasEntered }
        guard let row = manager.sendingSessions.first else { return XCTFail("no row") }
        stub.reportFinish("server rejected file")
        try await waitUntil { manager.sendingSessions.first?.finished == true }
        XCTAssertEqual(manager.sendingSessions.first?.errorMessage, "server rejected file")
        stub.release.signal()
        try await start.value
        XCTAssertEqual(manager.sendingSessions.count, 1)
        XCTAssertEqual(manager.sendingSessions.first?.errorMessage, "server rejected file")
        XCTAssertTrue(manager.sendingSessions.first?.finished == true)
        // The already-received server error stays a single presentation even if the callback is delivered again.
        stub.reportFinish("server rejected file")
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(manager.sendingSessions.count, 1)
        XCTAssertEqual(manager.sendingSessions.first?.errorMessage, "server rejected file")
        // A late publication must not resurrect a finished row in activeSessions.
        manager.cancel(sessionID: row.id)
        XCTAssertEqual(stub.closeCount, 0, "a finished row must never own an active session")
    }
}
