import Foundation
import XCTest

@testable import Policy

/// The tunnel-failure takeover rule (HK-P1-03).
///
/// The defect these cover: the extension created a `LibboxCommandServer` and never attached a
/// failure reporter, so the first unexpected engine exit only reached a Go log line and the
/// NetworkExtension session stayed up, connected and carrying nothing. The rule has to forward
/// that report to `cancelTunnelWithError` exactly once, and it has to keep the two cases where
/// cancelling would be wrong silent: an active stop, and a report from a session that is gone.
final class TunnelFailureTakeoverTests: XCTestCase {
    // MARK: - One abnormal exit

    func testTheFirstReportOfALiveSessionCancels() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        XCTAssertEqual(takeover.decide(session: session), .cancel)
    }

    func testASecondReportOfTheSameSessionIsDropped() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        XCTAssertEqual(takeover.decide(session: session), .cancel)
        XCTAssertEqual(takeover.decide(session: session), .dropAlreadyReported)
        XCTAssertEqual(takeover.decide(session: session), .dropAlreadyReported)
    }

    /// Concurrent duplicates must still produce one cancel. The Go side reports once per
    /// generation, but the reporter is also called by the platform bridge and a reload can put two
    /// reporters in flight, so the rule cannot assume a single caller.
    func testConcurrentReportsProduceExactlyOneCancel() {
        let gate = TunnelFailureGate()
        let session = gate.beginSession()
        let calls = NSMutableArray()
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: 64) { _ in
            lock.lock()
            defer { lock.unlock() }
            calls.add(String(describing: gate.decide(session: session)))
        }
        let decisions = calls.compactMap { $0 as? String }
        XCTAssertEqual(decisions.count, 64)
        XCTAssertEqual(decisions.filter { $0 == "cancel" }.count, 1, "exactly one report may cancel the session")
        XCTAssertEqual(decisions.filter { $0 == "dropAlreadyReported" }.count, 63)
    }

    // MARK: - Active stop is silent

    func testAReportAfterTheStopBeganDoesNotCancel() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        takeover.beginStop()
        XCTAssertEqual(takeover.decide(session: session), .dropStopping)
    }

    func testAStopIsIdempotentAndLegalBeforeAnySession() {
        var takeover = TunnelFailureTakeover()
        takeover.beginStop()
        // No session has begun: nothing may cancel, and the zero session must not be mistaken for
        // a live one.
        XCTAssertEqual(takeover.decide(session: 0), .dropStopping)
        let session = takeover.beginSession()
        XCTAssertEqual(takeover.decide(session: session), .cancel)
    }

    // MARK: - Old sessions are rejected

    func testAReportFromAnEarlierSessionIsRejected() {
        var takeover = TunnelFailureTakeover()
        let first = takeover.beginSession()
        let second = takeover.beginSession()
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(takeover.decide(session: first), .dropStaleSession)
        XCTAssertEqual(takeover.decide(session: second), .cancel)
    }

    func testAReportFromAnUnknownFutureSessionIsRejected() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        XCTAssertEqual(takeover.decide(session: session + 1), .dropStaleSession)
    }

    // MARK: - Restart

    /// After a failure the session is stopped and the client's On-Demand policy starts a new one.
    /// The new session must be able to cancel: the rule is per session, not per process.
    func testANewSessionAfterAReportedFailureCanCancelAgain() {
        var takeover = TunnelFailureTakeover()
        let first = takeover.beginSession()
        XCTAssertEqual(takeover.decide(session: first), .cancel)
        takeover.beginStop()
        let second = takeover.beginSession()
        XCTAssertEqual(takeover.decide(session: first), .dropStaleSession)
        XCTAssertEqual(takeover.decide(session: second), .cancel)
    }

    /// A start that never reached `beginSession` (the provider was recreated, or the start was
    /// superseded before the failure rule was armed) cannot cancel the session that replaced it.
    func testTheSessionNumberIsMonotonic() {
        var takeover = TunnelFailureTakeover()
        var numbers: [UInt64] = []
        for _ in 0 ..< 8 {
            numbers.append(takeover.beginSession())
        }
        XCTAssertEqual(numbers, numbers.sorted())
        XCTAssertEqual(Set(numbers).count, numbers.count)
    }

    // MARK: - The gate

    func testTheGateReportsTheCurrentSession() {
        let gate = TunnelFailureGate()
        XCTAssertEqual(gate.currentSession(), 0)
        let first = gate.beginSession()
        XCTAssertEqual(gate.currentSession(), first)
        let second = gate.beginSession()
        XCTAssertEqual(gate.currentSession(), second)
        XCTAssertEqual(gate.decide(session: first), .dropStaleSession)
        gate.beginStop()
        XCTAssertEqual(gate.decide(session: second), .dropStopping)
    }

    /// A stop that lands between two sessions must not silence the second one: `beginSession`
    /// clears the stop flag. This is the "an old start was superseded" case.
    func testAStopBeforeTheNextSessionDoesNotSilenceIt() {
        let gate = TunnelFailureGate()
        let first = gate.beginSession()
        gate.beginStop()
        let second = gate.beginSession()
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(gate.decide(session: first), .dropStaleSession)
        XCTAssertEqual(gate.decide(session: second), .cancel)
    }
}
