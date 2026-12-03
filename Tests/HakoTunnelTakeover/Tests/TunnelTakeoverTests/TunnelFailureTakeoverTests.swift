import Foundation
import XCTest

@testable import Policy

/// The tunnel-failure takeover rule (HK-P1-03).
///
/// The defect these cover: the extension created a `LibboxCommandServer` and never attached a
/// failure reporter, so the first unexpected engine exit only reached a Go log line and the
/// NetworkExtension session stayed up, connected and carrying nothing. The rule has to forward
/// that report to `cancelTunnelWithError` exactly once, and it has to keep the cases where
/// cancelling would be wrong silent: an active stop, a session that is gone, and a bridge that a
/// later TUN open replaced.
///
/// HK-P1-03-R2 adds the case the first revision got wrong: a platform-settings rebuild stops the
/// service and starts a new one **inside the same session**. The stop latch must not survive into
/// the rebuilt service. `beginServiceRestart` is that re-arm, and the tests below pin both its
/// success path (new service can cancel once) and its guard (a stop newer than the in-flight start
/// keeps the rule closed).
final class TunnelFailureTakeoverTests: XCTestCase {
    // MARK: - One abnormal exit

    func testTheFirstReportOfALiveSessionCancels() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        XCTAssertEqual(takeover.decideCoreReport(session: session), .cancel)
    }

    func testASecondReportOfTheSameSessionIsDropped() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        XCTAssertEqual(takeover.decideCoreReport(session: session), .cancel)
        XCTAssertEqual(takeover.decideCoreReport(session: session), .dropAlreadyReported)
        XCTAssertEqual(takeover.decideCoreReport(session: session), .dropAlreadyReported)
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
            calls.add(String(describing: gate.decideCoreReport(session: session)))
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
        XCTAssertEqual(takeover.decideCoreReport(session: session), .dropStopping)
    }

    func testAStopIsIdempotentAndLegalBeforeAnySession() {
        var takeover = TunnelFailureTakeover()
        takeover.beginStop()
        // No session has begun: nothing may cancel, and the zero session must not be mistaken for
        // a live one.
        XCTAssertEqual(takeover.decideCoreReport(session: 0), .dropStopping)
        let session = takeover.beginSession()
        XCTAssertEqual(takeover.decideCoreReport(session: session), .cancel)
    }

    // MARK: - Old sessions are rejected

    func testAReportFromAnEarlierSessionIsRejected() {
        var takeover = TunnelFailureTakeover()
        let first = takeover.beginSession()
        let second = takeover.beginSession()
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(takeover.decideCoreReport(session: first), .dropStaleSession)
        XCTAssertEqual(takeover.decideCoreReport(session: second), .cancel)
    }

    func testAReportFromAnUnknownFutureSessionIsRejected() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        XCTAssertEqual(takeover.decideCoreReport(session: session + 1), .dropStaleSession)
    }

    // MARK: - Restart

    /// After a failure the session is stopped and the client's On-Demand policy starts a new one.
    /// The new session must be able to cancel: the rule is per session, not per process.
    func testANewSessionAfterAReportedFailureCanCancelAgain() {
        var takeover = TunnelFailureTakeover()
        let first = takeover.beginSession()
        XCTAssertEqual(takeover.decideCoreReport(session: first), .cancel)
        takeover.beginStop()
        let second = takeover.beginSession()
        XCTAssertEqual(takeover.decideCoreReport(session: first), .dropStaleSession)
        XCTAssertEqual(takeover.decideCoreReport(session: second), .cancel)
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

    // MARK: - HK-P1-03-R2: a rebuild inside one session

    /// The counterexample: `performApply(reinstallsPlatformSettings: true)` calls `stopService()`
    /// and then `startService()` without a new session. Before the fix the stop latch survived and
    /// both reports of the rebuilt service were `.dropStopping`.
    func testASuccessfulRebuildRearmsTheRuleAndTheNewServiceReportsOnce() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        // Rebuild: the provider stops the old service first.
        takeover.beginStop()
        XCTAssertEqual(takeover.decideCoreReport(session: session), .dropStopping)
        // startService() re-arms the rule for the service instance it is about to run.
        let restartedGeneration = takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken)
        XCTAssertNotNil(restartedGeneration)
        // The rebuilt service reports twice: exactly one cancel, and it is the first report whose
        // reason the caller passes to `cancelTunnelWithError`.
        XCTAssertEqual(takeover.decideCoreReport(session: session), .cancel)
        XCTAssertEqual(takeover.decideCoreReport(session: session), .dropAlreadyReported)
    }

    /// The cancellation carries the FIRST reason: the caller only passes a reason to
    /// `cancelTunnelWithError` when the decision is `.cancel`, so a later report's reason must
    /// never replace the first one.
    func testOnlyTheFirstReportedReasonIsDelivered() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        var delivered: [String] = []
        for reason in ["first: engine read", "second: engine wait"] {
            if takeover.decideCoreReport(session: session) == .cancel {
                delivered.append(reason)
            }
        }
        XCTAssertEqual(delivered, ["first: engine read"])
    }

    /// A stop that arrives while the start attempt is already in flight is newer than that start:
    /// the attempt must not re-open the gate the stop just closed.
    func testAStopNewerThanAnInFlightStartKeepsTheRuleClosed() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        let tokenAtAttemptStart = takeover.stopToken
        takeover.beginStop() // the stop wins the race
        XCTAssertNil(takeover.beginServiceRestart(ifStopTokenIs: tokenAtAttemptStart))
        XCTAssertEqual(takeover.decideCoreReport(session: session), .dropStopping)
    }

    /// A rebuild's old generation must not be able to report through the platform bridge after
    /// the replacement bridge exists - the new generation is the only live one.
    func testAnOldPlatformBridgeGenerationIsRejectedAfterARebuild() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        let oldBridge = takeover.beginPlatformBridge()
        // Rebuild.
        takeover.beginStop()
        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken))
        let newBridge = takeover.beginPlatformBridge()
        XCTAssertEqual(takeover.decidePlatformReport(session: session, generation: oldBridge), .dropStaleGeneration)
        XCTAssertEqual(takeover.decidePlatformReport(session: session, generation: newBridge), .cancel)
        XCTAssertEqual(takeover.decideCoreReport(session: session), .dropAlreadyReported)
    }

    func testAPlatformReportFromAnOlderSessionIsRejected() {
        var takeover = TunnelFailureTakeover()
        let first = takeover.beginSession()
        let bridge = takeover.beginPlatformBridge()
        let second = takeover.beginSession()
        _ = takeover.beginPlatformBridge()
        XCTAssertEqual(takeover.decidePlatformReport(session: first, generation: bridge), .dropStaleSession)
        XCTAssertEqual(takeover.decidePlatformReport(session: second, generation: bridge), .dropStaleGeneration)
    }

    /// The two report sources share the one cancel: a platform bridge failure that arrived first
    /// makes the core's later report a duplicate, not a second cancellation.
    func testTheCoreAndPlatformReportsShareTheOneCancel() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        let bridge = takeover.beginPlatformBridge()
        XCTAssertEqual(takeover.decidePlatformReport(session: session, generation: bridge), .cancel)
        XCTAssertEqual(takeover.decideCoreReport(session: session), .dropAlreadyReported)
    }

    /// A rebuild retires the old bridge even when the new service ends up on the direct transport
    /// and no replacement bridge is created: the old one still belongs to the TUN the rebuild closed.
    func testARebuildRetiresTheOldBridgeEvenWithoutANewOne() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        let oldBridge = takeover.beginPlatformBridge()
        takeover.beginStop()
        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken))
        XCTAssertEqual(takeover.decidePlatformReport(session: session, generation: oldBridge), .dropStaleGeneration)
        // The rebuilt service itself can still report through the core entry, exactly once.
        XCTAssertEqual(takeover.decideCoreReport(session: session), .cancel)
        XCTAssertEqual(takeover.decideCoreReport(session: session), .dropAlreadyReported)
    }

    /// A genuine user stop after a successful rebuild must be silent again for both sources.
    func testATrueStopAfterARebuildIsSilent() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        takeover.beginStop()
        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken))
        let bridge = takeover.beginPlatformBridge()
        takeover.beginStop()
        XCTAssertEqual(takeover.decideCoreReport(session: session), .dropStopping)
        XCTAssertEqual(takeover.decidePlatformReport(session: session, generation: bridge), .dropStopping)
    }

    // MARK: - The gate

    func testTheGateReportsTheCurrentSession() {
        let gate = TunnelFailureGate()
        XCTAssertEqual(gate.currentSession(), 0)
        let first = gate.beginSession()
        XCTAssertEqual(gate.currentSession(), first)
        let second = gate.beginSession()
        XCTAssertEqual(gate.currentSession(), second)
        XCTAssertEqual(gate.decideCoreReport(session: first), .dropStaleSession)
        gate.beginStop()
        XCTAssertEqual(gate.decideCoreReport(session: second), .dropStopping)
    }

    /// A stop that lands between two sessions must not silence the second one: `beginSession`
    /// clears the stop flag and bumps the stop token.
    func testAStopBeforeTheNextSessionDoesNotSilenceIt() {
        let gate = TunnelFailureGate()
        let first = gate.beginSession()
        gate.beginStop()
        let second = gate.beginSession()
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(gate.decideCoreReport(session: first), .dropStaleSession)
        XCTAssertEqual(gate.decideCoreReport(session: second), .cancel)
    }

    func testTheGateRunsTheRebuildTransitionUnderItsLock() {
        let gate = TunnelFailureGate()
        let session = gate.beginSession()
        let token = gate.currentStopToken()
        gate.beginStop()
        XCTAssertNil(gate.beginServiceRestart(ifStopTokenIs: token))
        XCTAssertEqual(gate.decideCoreReport(session: session), .dropStopping)

        let restarted = gate.beginServiceRestart(ifStopTokenIs: gate.currentStopToken())
        XCTAssertNotNil(restarted)
        let bridge = gate.beginPlatformBridgeGeneration()
        XCTAssertEqual(gate.decidePlatformReport(session: session, generation: bridge), .cancel)
        XCTAssertEqual(gate.decideCoreReport(session: session), .dropAlreadyReported)
    }
}
