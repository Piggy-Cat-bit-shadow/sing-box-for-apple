import Foundation
import XCTest

@testable import Policy

/// The tunnel-failure takeover rule (HK-P1-03).
///
/// The defect these cover: the extension created a `LibboxCommandServer` and never attached a
/// failure reporter, so the first unexpected engine exit only reached a Go log line and the
/// NetworkExtension session stayed up, connected and carrying nothing. The rule has to forward
/// that report to `cancelTunnelWithError` exactly once, and it has to keep the cases where
/// cancelling would be wrong silent: an active stop, a session that is gone, a bridge that a later
/// TUN open replaced, and a callback that was claimed for a TUN a rebuild replaced.
///
/// HK-P1-03-R2: a platform-settings rebuild stops the service and starts a new one **inside the
/// same session**. The stop latch must not survive into the rebuilt service, and a live reload
/// that keeps the same TUN must not hand out a second report.
///
/// HK-P1-03-R3: libbox releases its generation lock before it calls the reporter, so a callback
/// claimed for the old TUN can be delivered after the rebuild opened the new one. The report now
/// carries the generation its claim accepted; a report whose number is not the service's current
/// generation is dropped **before** the duplicate check, so it cannot consume the replacement's one
/// report and cancel it with the old reason.
final class TunnelFailureTakeoverTests: XCTestCase {
    // MARK: - One abnormal exit

    func testTheFirstReportOfALiveSessionCancels() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 1), .cancel)
    }

    func testASecondReportOfTheSameSessionIsDropped() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 1), .cancel)
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 1), .dropAlreadyReported)
    }

    /// The provider has not adopted a libbox generation yet on the first apply of a session; the
    /// first report's number becomes the current one (there is no earlier TUN in that session it
    /// could be confused with).
    func testTheFirstReportAdoptsItsGenerationWhenTheProviderHasNotSyncedOne() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        XCTAssertNil(takeover.coreGeneration)
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 7), .cancel)
        XCTAssertEqual(takeover.coreGeneration, 7)
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 8), .dropStaleGeneration)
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
            calls.add(String(describing: gate.decideCoreReport(session: session, generation: 1)))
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
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 1), .dropStopping)
    }

    func testAStopIsIdempotentAndLegalBeforeAnySession() {
        var takeover = TunnelFailureTakeover()
        takeover.beginStop()
        // No session has begun: nothing may cancel, and the zero session must not be mistaken for
        // a live one.
        XCTAssertEqual(takeover.decideCoreReport(session: 0, generation: 0), .dropStopping)
        let session = takeover.beginSession()
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 1), .cancel)
    }

    // MARK: - Old sessions are rejected

    func testAReportFromAnEarlierSessionIsRejected() {
        var takeover = TunnelFailureTakeover()
        let first = takeover.beginSession()
        let second = takeover.beginSession()
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(takeover.decideCoreReport(session: first, generation: 1), .dropStaleSession)
        XCTAssertEqual(takeover.decideCoreReport(session: second, generation: 1), .cancel)
    }

    func testAReportFromAnUnknownFutureSessionIsRejected() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        XCTAssertEqual(takeover.decideCoreReport(session: session + 1, generation: 1), .dropStaleSession)
    }

    // MARK: - Restart

    /// After a failure the session is stopped and the client's On-Demand policy starts a new one.
    /// The new session must be able to cancel: the rule is per session, not per process.
    func testANewSessionAfterAReportedFailureCanCancelAgain() {
        var takeover = TunnelFailureTakeover()
        let first = takeover.beginSession()
        XCTAssertEqual(takeover.decideCoreReport(session: first, generation: 1), .cancel)
        takeover.beginStop()
        let second = takeover.beginSession()
        XCTAssertEqual(takeover.decideCoreReport(session: first, generation: 1), .dropStaleSession)
        XCTAssertEqual(takeover.decideCoreReport(session: second, generation: 1), .cancel)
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

    /// The R2 counterexample: `performApply(reinstallsPlatformSettings: true)` calls `stopService()`
    /// and then `startService()` without a new session. Before the fix the stop latch survived and
    /// both reports of the rebuilt service were `.dropStopping`.
    func testASuccessfulRebuildRearmsTheRuleAndTheNewServiceReportsOnce() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        // The first service is published by the initial start.
        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 1))
        // Rebuild: the provider stops the old service first.
        takeover.beginStop()
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 1), .dropStopping)
        // The apply reopened the TUN; the provider re-arms with that generation.
        let restartedGeneration = takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 2)
        XCTAssertNotNil(restartedGeneration)
        // The rebuilt service reports twice: exactly one cancel, and it is the first report whose
        // reason the caller passes to `cancelTunnelWithError`.
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 2), .cancel)
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 2), .dropAlreadyReported)
    }

    /// The cancellation carries the FIRST reason: the caller only passes a reason to
    /// `cancelTunnelWithError` when the decision is `.cancel`, so a later report's reason must
    /// never replace the first one.
    func testOnlyTheFirstReportedReasonIsDelivered() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        var delivered: [String] = []
        for reason in ["first: engine read", "second: engine wait"] {
            if takeover.decideCoreReport(session: session, generation: 1) == .cancel {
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
        XCTAssertNil(takeover.beginServiceRestart(ifStopTokenIs: tokenAtAttemptStart, coreGeneration: 1))
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 1), .dropStopping)
    }

    /// A rebuild's old generation must not be able to report through the platform bridge after
    /// the replacement bridge exists - the new generation is the only live one.
    func testAnOldPlatformBridgeGenerationIsRejectedAfterARebuild() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        let oldBridge = takeover.beginPlatformBridge()
        // Rebuild.
        takeover.beginStop()
        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 2))
        let newBridge = takeover.beginPlatformBridge()
        XCTAssertEqual(takeover.decidePlatformReport(session: session, generation: oldBridge), .dropStaleGeneration)
        XCTAssertEqual(takeover.decidePlatformReport(session: session, generation: newBridge), .cancel)
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 2), .dropAlreadyReported)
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
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 1), .dropAlreadyReported)
    }

    /// A rebuild retires the old bridge even when the new service ends up on the direct transport
    /// and no replacement bridge is created: the old one still belongs to the TUN the rebuild closed.
    func testARebuildRetiresTheOldBridgeEvenWithoutANewOne() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        let oldBridge = takeover.beginPlatformBridge()
        takeover.beginStop()
        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 2))
        XCTAssertEqual(takeover.decidePlatformReport(session: session, generation: oldBridge), .dropStaleGeneration)
        // The rebuilt service itself can still report through the core entry, exactly once.
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 2), .cancel)
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 2), .dropAlreadyReported)
    }

    /// A genuine user stop after a successful rebuild must be silent again for both sources.
    func testATrueStopAfterARebuildIsSilent() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        takeover.beginStop()
        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 2))
        let bridge = takeover.beginPlatformBridge()
        takeover.beginStop()
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 2), .dropStopping)
        XCTAssertEqual(takeover.decidePlatformReport(session: session, generation: bridge), .dropStopping)
    }

    // MARK: - HK-P1-03-R3: a delayed callback from the replaced TUN

    /// The R3 race: a callback was claimed for generation 1, the rebuild published generation 2,
    /// and only then does the old callback arrive. It must be dropped as a stale generation and,
    /// crucially, must not consume the new service's one report.
    func testACallbackClaimedForTheReplacedTunIsDroppedAfterARebuild() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 1))
        // The old engine claims its report before the rebuild starts, but the platform call is
        // delayed past the rebuild.
        takeover.beginStop()
        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 2))
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 1), .dropStaleGeneration)
        // The replacement still gets its own single report.
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 2), .cancel)
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 2), .dropAlreadyReported)
    }

    /// A stale-generation report arriving after the replacement already cancelled is not a second
    /// cancellation, and it does not replace the first reason.
    func testAStaleCallbackAfterTheReplacementCancelledIsDropped() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 1))
        takeover.beginStop()
        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 2))
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 2), .cancel)
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 1), .dropStaleGeneration)
    }

    /// A live reload (`unchanged`/`applied_live`) keeps the same TUN, so the provider must not
    /// call `beginServiceRestart`; the first failure's entitlement survives and the second report
    /// of the same generation is a duplicate, not a second cancel.
    func testALiveReloadDoesNotResetTheReportEntitlement() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 1))
        let serviceGeneration = takeover.serviceGeneration
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 1), .cancel)
        // A live reload happened: no beginServiceRestart, same generation, same service instance.
        XCTAssertEqual(takeover.serviceGeneration, serviceGeneration)
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 1), .dropAlreadyReported)
    }

    /// The same live reload must not let a *stale* generation in either: the adopted number stays
    /// in force until a real reinstall replaces it.
    func testALiveReloadKeepsRejectingAnOlderGeneration() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 2))
        // No re-arm (live reload).
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 1), .dropStaleGeneration)
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 2), .cancel)
    }

    // MARK: - The gate

    func testTheGateReportsTheCurrentSession() {
        let gate = TunnelFailureGate()
        XCTAssertEqual(gate.currentSession(), 0)
        let first = gate.beginSession()
        XCTAssertEqual(gate.currentSession(), first)
        let second = gate.beginSession()
        XCTAssertEqual(gate.currentSession(), second)
        XCTAssertEqual(gate.decideCoreReport(session: first, generation: 1), .dropStaleSession)
        gate.beginStop()
        XCTAssertEqual(gate.decideCoreReport(session: second, generation: 1), .dropStopping)
    }

    /// A stop that lands between two sessions must not silence the second one: `beginSession`
    /// clears the stop flag and bumps the stop token.
    func testAStopBeforeTheNextSessionDoesNotSilenceIt() {
        let gate = TunnelFailureGate()
        let first = gate.beginSession()
        gate.beginStop()
        let second = gate.beginSession()
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(gate.decideCoreReport(session: first, generation: 1), .dropStaleSession)
        XCTAssertEqual(gate.decideCoreReport(session: second, generation: 1), .cancel)
    }

    func testTheGateExposesTheCoreGenerationTheProviderCompares() {
        let gate = TunnelFailureGate()
        let session = gate.beginSession()
        XCTAssertNil(gate.currentCoreGeneration(), "a fresh session has not adopted a generation yet")
        XCTAssertNotNil(gate.beginServiceRestart(ifStopTokenIs: gate.currentStopToken(), coreGeneration: 4))
        XCTAssertEqual(gate.currentCoreGeneration(), 4)
        // A live reload does not call beginServiceRestart; the adopted number stays.
        XCTAssertEqual(gate.currentCoreGeneration(), 4)
        // A new session forgets it; the first report of that session may adopt its own.
        _ = gate.beginSession()
        XCTAssertNil(gate.currentCoreGeneration())
        XCTAssertEqual(gate.decideCoreReport(session: gate.currentSession(), generation: 9), .cancel)
    }

    func testTheGateRunsTheRebuildTransitionUnderItsLock() {
        let gate = TunnelFailureGate()
        let session = gate.beginSession()
        let token = gate.currentStopToken()
        gate.beginStop()
        XCTAssertNil(gate.beginServiceRestart(ifStopTokenIs: token, coreGeneration: 2))
        XCTAssertEqual(gate.decideCoreReport(session: session, generation: 2), .dropStopping)

        let restarted = gate.beginServiceRestart(ifStopTokenIs: gate.currentStopToken(), coreGeneration: 3)
        XCTAssertNotNil(restarted)
        let bridge = gate.beginPlatformBridgeGeneration()
        XCTAssertEqual(gate.decidePlatformReport(session: session, generation: bridge), .cancel)
        XCTAssertEqual(gate.decideCoreReport(session: session, generation: 3), .dropAlreadyReported)
        XCTAssertEqual(gate.decideCoreReport(session: session, generation: 2), .dropStaleGeneration)
    }

    // MARK: - Publish and adoption are one ordered decision (HK-P1-03-R3)

    /// The window this fixes: the core publishes a new generation inside the apply, but the provider
    /// learns its number only after the apply returns. A report delivered in between used to be
    /// judged against the generation the rebuild was replacing, so a real failure of the old TUN
    /// could cancel the tunnel that had just replaced it. The report is held until adoption, where
    /// the replaced generation is stale by construction.
    func testAReportDuringAnApplyIsHeldUntilTheNewGenerationIsAdopted() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 1))

        // The apply that publishes generation 2 is in flight: the report names generation 1, after
        // the core published 2 but before the provider adopted it.
        takeover.beginApply()
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 1), .deferred)
        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 2))
        takeover.endApply()

        let held = takeover.drainDeferredCoreReports()
        XCTAssertEqual(held.count, 1)
        XCTAssertEqual(held.first?.decision, .dropStaleGeneration)

        // The replacement keeps its own one report.
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 2), .cancel)
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 2), .dropAlreadyReported)
    }

    /// A live apply publishes nothing, so the generation stays current: the held report is a real
    /// failure of the running tunnel and must still cancel once.
    func testAReportDuringALiveApplyIsHeldAndStillCancels() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 1))

        takeover.beginApply()
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 1), .deferred)
        takeover.endApply()

        let held = takeover.drainDeferredCoreReports()
        XCTAssertEqual(held.count, 1)
        XCTAssertEqual(held.first?.decision, .cancel)
    }

    /// A stop that begins during the apply is newer than the report: the held report stays silent.
    func testAStopThatBeganDuringAnApplyWinsOverAHeldReport() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 1))

        takeover.beginApply()
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 1), .deferred)
        takeover.beginStop()
        takeover.endApply()

        XCTAssertEqual(takeover.drainDeferredCoreReports().first?.decision, .dropStopping)
    }

    /// Only the current session's reports are held: a stale session is rejected immediately and
    /// never consumes the post-apply verdict.
    func testAReportFromAnEarlierSessionIsNeverHeld() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 1))

        takeover.beginApply()
        XCTAssertEqual(takeover.decideCoreReport(session: session - 1, generation: 1), .dropStaleSession)
        takeover.endApply()
        XCTAssertTrue(takeover.drainDeferredCoreReports().isEmpty)
    }

    /// `claim` allows one report per generation; the same report delivered twice is held once, so
    /// the post-apply verdict cannot be applied twice.
    func testOneGenerationIsHeldOnce() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 1))

        takeover.beginApply()
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 1), .deferred)
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 1), .deferred)
        takeover.endApply()

        XCTAssertEqual(takeover.drainDeferredCoreReports().count, 1)
    }

    // MARK: - The platform bridge uses the same window

    /// A rebuild creates the replacement bridge inside the apply, so a failure of the bridge it
    /// replaces is stale once the new bridge generation is adopted.
    func testAPlatformReportDuringARebuildIsHeldUntilTheBridgeGenerationIsAdopted() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 1))
        let oldBridge = takeover.beginPlatformBridge()

        takeover.beginApply()
        XCTAssertEqual(takeover.decidePlatformReport(session: session, generation: oldBridge), .deferred)
        let newBridge = takeover.beginPlatformBridge()
        takeover.endApply()

        let held = takeover.drainDeferredPlatformReports()
        XCTAssertEqual(held.count, 1)
        XCTAssertEqual(held.first?.decision, .dropStaleGeneration)

        // The replacement bridge keeps its own one report.
        XCTAssertEqual(takeover.decidePlatformReport(session: session, generation: newBridge), .cancel)
    }

    /// A live apply keeps the bridge: the held report is a real failure of the running transport.
    func testAPlatformReportDuringALiveApplyIsHeldAndStillCancels() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 1))
        let bridge = takeover.beginPlatformBridge()

        takeover.beginApply()
        XCTAssertEqual(takeover.decidePlatformReport(session: session, generation: bridge), .deferred)
        takeover.endApply()

        XCTAssertEqual(takeover.drainDeferredPlatformReports().first?.decision, .cancel)
    }

    // MARK: - Overlapping applies and the replacement's own stop

    /// `startService` adopts and closes outside the service lifecycle lock, so a second attempt can
    /// begin before the first closes. The first close must not end the window the second attempt
    /// still owns: the report held for it is judged against the generation the second adopts.
    func testAnEarlierApplyCannotCloseALaterApplyWindow() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 1))

        takeover.beginApply() // A: a live apply
        takeover.beginApply() // B: the rebuild, which has not published yet
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 1), .deferred)

        XCTAssertFalse(takeover.endApply()) // A closes its own window; B still owns one
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 1), .deferred)

        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 2))
        XCTAssertTrue(takeover.endApply()) // B closes; now the held report is judged
        XCTAssertEqual(takeover.drainDeferredCoreReports().first?.decision, .dropStaleGeneration)
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 2), .cancel)
    }

    /// A platform-settings rebuild stops the service on purpose. That stop must not silence the
    /// replacement's own first core report: the provider re-opens the latch for it, and the held
    /// report cancels once after adoption.
    func testAReplacementKeepsTheNewCoreFirstReport() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 1))

        takeover.beginStop() // the rebuild closes the old service
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 1), .dropStopping)
        XCTAssertTrue(takeover.beginReplacement(ifStopTokenIs: takeover.stopToken)) // the provider re-opens the latch for the replacement
        takeover.beginApply()
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 2), .deferred)

        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 2))
        XCTAssertTrue(takeover.endApply())
        XCTAssertEqual(takeover.drainDeferredCoreReports().first?.decision, .cancel)
    }

    /// The same for the replacement bridge: it is created inside the apply and its first report
    /// must still count after adoption.
    func testAReplacementKeepsTheNewBridgeFirstReport() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 1))

        takeover.beginStop()
        XCTAssertTrue(takeover.beginReplacement(ifStopTokenIs: takeover.stopToken))
        takeover.beginApply()
        let bridge = takeover.beginPlatformBridge()
        XCTAssertEqual(takeover.decidePlatformReport(session: session, generation: bridge), .deferred)

        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 2))
        XCTAssertTrue(takeover.endApply())
        XCTAssertEqual(takeover.drainDeferredPlatformReports().first?.decision, .cancel)
    }

    /// A genuine stop that arrives while the replacement is in flight is newer than the attempt:
    /// adoption refuses with the stale token and the held report stays silent.
    func testAGenuineStopDuringAReplacementDropsTheHeldReport() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 1))

        takeover.beginStop()
        XCTAssertTrue(takeover.beginReplacement(ifStopTokenIs: takeover.stopToken))
        takeover.beginApply()
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 2), .deferred)

        let tokenAtAttemptStart = takeover.stopToken
        takeover.beginStop() // the user stops while the replacement is in flight
        XCTAssertNil(takeover.beginServiceRestart(ifStopTokenIs: tokenAtAttemptStart, coreGeneration: 2))
        XCTAssertTrue(takeover.endApply())
        XCTAssertEqual(takeover.drainDeferredCoreReports().first?.decision, .dropStopping)
    }

    /// The close and the judgement are one call: the held report is returned by the same step that
    /// ends the window, so a new attempt cannot begin in between and be judged by the earlier close.
    func testFinishApplyClosesAndJudgesInOneStep() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 1))
        takeover.beginApply()
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 1), .deferred)

        let held = takeover.finishApply()
        XCTAssertEqual(held?.core.first?.decision, .cancel)
        XCTAssertEqual(held?.platform.count, 0)
    }

    /// A genuine stop that arrives after the rebuild's own stop but before the replacement starts
    /// must win: the token guard refuses to re-open the latch, so the replacement's report is
    /// dropped as stopping rather than cancelling.
    func testAStopNewerThanTheReplacementKeepsTheLatchClosed() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 1))
        takeover.beginStop() // the rebuild's own stop
        let tokenAfterOurStop = takeover.stopToken
        takeover.beginStop() // the user's stop arrives before the replacement starts

        XCTAssertFalse(takeover.beginReplacement(ifStopTokenIs: tokenAfterOurStop))
        takeover.beginApply()
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 2), .dropStopping)
        XCTAssertTrue(takeover.endApply())
    }

    /// The token `beginStop()` returned for the rebuild is the only one that may re-open the latch
    /// or re-arm adoption: a genuine stop arriving after it bumps the token and must win for both.
    func testTheRebuildStopTokenGuardsBothLatchAndAdoption() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 1))

        let rebuildStop = takeover.beginStop() // the rebuild's own stop
        let userStop = takeover.beginStop() // a genuine stop arrives before the replacement starts
        XCTAssertNotEqual(rebuildStop, userStop)

        XCTAssertFalse(takeover.beginReplacement(ifStopTokenIs: rebuildStop))
        XCTAssertNil(takeover.beginServiceRestart(ifStopTokenIs: rebuildStop, coreGeneration: 2))
        takeover.beginApply()
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 2), .dropStopping)
        XCTAssertTrue(takeover.endApply())
    }

    /// `finishApply()` itself must keep the window open while another attempt is in flight: the
    /// production entry point's depth guard, not just its drain, is what the overlap protection
    /// rests on. `testAnEarlierApplyCannotCloseALaterApplyWindow` drives `endApply()`, so without
    /// this a refactor of `finishApply()` could drop the guard and stay green.
    func testFinishApplyKeepsTheWindowOpenWhileAnotherAttemptIsInFlight() {
        var takeover = TunnelFailureTakeover()
        let session = takeover.beginSession()
        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 1))
        takeover.beginApply()
        takeover.beginApply()
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 1), .deferred)

        XCTAssertNil(takeover.finishApply()) // one attempt closed; the other still holds the window
        XCTAssertEqual(takeover.decideCoreReport(session: session, generation: 1), .deferred)

        XCTAssertNotNil(takeover.beginServiceRestart(ifStopTokenIs: takeover.stopToken, coreGeneration: 2))
        let held = takeover.finishApply()
        XCTAssertEqual(held?.core.first?.decision, .dropStaleGeneration)
    }
}
