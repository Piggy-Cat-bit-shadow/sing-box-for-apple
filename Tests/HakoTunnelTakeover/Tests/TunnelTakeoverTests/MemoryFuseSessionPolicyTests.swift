import Dispatch
import Foundation
import XCTest

@testable import Policy

/// v0.1.74 fuse hotfix contract: protection belongs to one in-process tunnel session. A new
/// `beginSession()` always gets full protection; no durable record, recovery token or App policy
/// participates. Only an established tunnel's already-claimed cancellation briefly fences a
/// successor until `cancelTunnelWithError` has been issued.
final class MemoryFuseSessionPolicyTests: XCTestCase {
    private final class Locked<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value
        init(_ value: Value) { stored = value }
        func withLock<R>(_ body: (inout Value) -> R) -> R {
            lock.lock(); defer { lock.unlock() }
            return body(&stored)
        }
    }

    private let mib: UInt64 = 1024 * 1024

    private func established(_ gate: MemoryFuseTerminalGate, generation: Int64 = 7) -> UInt64 {
        let session = gate.beginSession()
        XCTAssertTrue(gate.bindExpectedGeneration(session: session, generation: generation))
        XCTAssertTrue(gate.markStartPublished(session: session))
        return session
    }

    func testEstablishedFuseClaimsExactlyOnceAndCanAcknowledgeOnlyItsOwnEvent() {
        let gate = MemoryFuseTerminalGate()
        let session = established(gate)
        let bytes = 47 * mib
        let claim = gate.claimTerminal(session: session, generation: 7, footprintBytes: bytes)
        XCTAssertEqual(claim, MemoryFuseTerminalClaim(
            session: session, generation: 7, footprintBytes: bytes, cancelEstablishedTunnel: true
        ))
        XCTAssertTrue(gate.isFused(session: session))
        XCTAssertNil(gate.claimTerminal(session: session, generation: 7, footprintBytes: bytes + 1))
        XCTAssertTrue(gate.acknowledgesTerminal(session: session, generation: 7, footprintBytes: bytes))
        XCTAssertFalse(gate.acknowledgesTerminal(session: session, generation: 7, footprintBytes: bytes + 1))
        XCTAssertFalse(gate.markStartPublished(session: session), "fused session must not announce success")
        gate.finishTerminalCancellation(session: session)
    }

    func testConcurrentReportsHaveOneTerminalWinner() {
        let gate = MemoryFuseTerminalGate()
        let session = established(gate)
        let winners = Locked(0)
        let group = DispatchGroup()
        for index in 0 ..< 16 {
            group.enter()
            DispatchQueue.global().async {
                if gate.claimTerminal(session: session, generation: 7, footprintBytes: UInt64(47 + index) * self.mib) != nil {
                    winners.withLock { $0 += 1 }
                }
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 3), .success)
        XCTAssertEqual(winners.withLock { $0 }, 1)
        gate.finishTerminalCancellation(session: session)
    }

    func testNormalStopWinsBeforeReportAndFuseCannotRewriteIt() {
        let gate = MemoryFuseTerminalGate()
        let session = established(gate)
        XCTAssertTrue(gate.beginStop(session: session))
        XCTAssertNil(gate.claimTerminal(session: session, generation: 7, footprintBytes: 47 * mib))
        XCTAssertFalse(gate.isFused(session: session))
        XCTAssertFalse(gate.markStartPublished(session: session))
    }

    func testNewSessionGetsFullProtectionAndOldCallbackCannotClaimIt() {
        let gate = MemoryFuseTerminalGate()
        let oldSession = established(gate)
        XCTAssertNotNil(gate.claimTerminal(session: oldSession, generation: 7, footprintBytes: 48 * mib))
        gate.finishTerminalCancellation(session: oldSession)

        // A reused Provider object, or a fresh process whose counter starts over, may reuse the
        // same numeric Go generation. Session identity, not that number, protects the successor.
        let newSession = gate.beginSession()
        XCTAssertEqual(newSession, oldSession + 1)
        XCTAssertFalse(gate.isFused(session: oldSession))
        XCTAssertTrue(gate.wasFused(session: oldSession), "an old start still unwinding must not publish success")
        XCTAssertFalse(gate.acknowledgesTerminal(session: oldSession, generation: 7, footprintBytes: 48 * mib))
        XCTAssertNil(gate.claimTerminal(session: oldSession, generation: 7, footprintBytes: 48 * mib))
        XCTAssertTrue(gate.bindExpectedGeneration(session: newSession, generation: 7))
        XCTAssertTrue(gate.markStartPublished(session: newSession))
        XCTAssertNotNil(gate.claimTerminal(session: newSession, generation: 7, footprintBytes: 47 * mib))
        XCTAssertTrue(gate.isFused(session: newSession))
        gate.finishTerminalCancellation(session: newSession)
    }

    func testRejectsUnboundStaleZeroAndNormalStopSessions() {
        let gate = MemoryFuseTerminalGate()
        let session = gate.beginSession()
        XCTAssertNil(gate.claimTerminal(session: session, generation: 0, footprintBytes: 47 * mib))
        XCTAssertNil(gate.claimTerminal(session: session, generation: 7, footprintBytes: 47 * mib), "unbound")
        XCTAssertTrue(gate.bindExpectedGeneration(session: session, generation: 7))
        XCTAssertNil(gate.claimTerminal(session: session, generation: 8, footprintBytes: 47 * mib))
        XCTAssertNil(gate.claimTerminal(session: session, generation: 7, footprintBytes: 0))
        XCTAssertFalse(gate.bindExpectedGeneration(session: session + 1, generation: 7))
        XCTAssertFalse(gate.beginStop(session: session + 1))
        XCTAssertTrue(gate.bindExpectedGeneration(session: session, generation: 0), "unbind is valid in process")
        XCTAssertNil(gate.claimTerminal(session: session, generation: 7, footprintBytes: 47 * mib))
        XCTAssertFalse(gate.isFused(session: session))
    }

    func testStartInProgressClaimsTerminalWithoutCancelAndMustNotPublishSuccess() {
        let gate = MemoryFuseTerminalGate()
        let session = gate.beginSession()
        XCTAssertTrue(gate.bindExpectedGeneration(session: session, generation: 9))
        let claim = gate.claimTerminal(session: session, generation: 9, footprintBytes: 47 * mib)
        XCTAssertEqual(claim?.cancelEstablishedTunnel, false)
        XCTAssertEqual(claim?.generation, 9)
        XCTAssertFalse(gate.markStartPublished(session: session))
        XCTAssertNil(gate.claimTerminal(session: session, generation: 9, footprintBytes: 48 * mib))
    }

    func testEstablishedCancelBoundaryWaitsOnlyUntilCancelIssuedThenAllowsNewSession() {
        let gate = MemoryFuseTerminalGate()
        let first = established(gate)
        XCTAssertNotNil(gate.claimTerminal(session: first, generation: 7, footprintBytes: 47 * mib))

        let started = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let successor = Locked(UInt64(0))
        DispatchQueue.global().async {
            started.signal()
            successor.withLock { $0 = gate.beginSession() }
            finished.signal()
        }
        XCTAssertEqual(started.wait(timeout: .now() + 3), .success)
        XCTAssertEqual(finished.wait(timeout: .now() + 0.05), .timedOut,
                       "successor must wait while the established tunnel cancel is still pending")
        gate.finishTerminalCancellation(session: first)
        XCTAssertEqual(finished.wait(timeout: .now() + 3), .success)
        let next = successor.withLock { $0 }
        XCTAssertEqual(next, first + 1)
        XCTAssertTrue(gate.bindExpectedGeneration(session: next, generation: 7))
        XCTAssertTrue(gate.markStartPublished(session: next))
    }

    func testStartCancellationDoesNotFenceSuccessorAndNoticeHasNoManualRecoveryInstructions() {
        let gate = MemoryFuseTerminalGate()
        let session = gate.beginSession()
        XCTAssertTrue(gate.bindExpectedGeneration(session: session, generation: 1))
        XCTAssertEqual(gate.claimTerminal(session: session, generation: 1, footprintBytes: 47 * mib)?.cancelEstablishedTunnel, false)
        XCTAssertEqual(gate.beginSession(), session + 1, "an unestablished start never issued a cancel to fence")

        let body = MemoryFuseSystemNoticeText.fuseBody(footprintBytes: 47 * mib)
        XCTAssertTrue(body.contains("47 MiB"))
        XCTAssertTrue(body.contains("You can reconnect directly."))
        XCTAssertFalse(body.contains("Reconnect manually"))
        XCTAssertFalse(body.contains("stays paused"))
        XCTAssertFalse(MemoryFusePolicy.localizedDescription.contains("Reconnect manually"))
        XCTAssertTrue(MemoryFusePolicy.localizedDescription.contains("reconnect directly"))
    }

    func testOldSessionScopedFailureStopCannotMarkOrConsumeSuccessorGate() {
        let failureGate = TunnelFailureGate()
        let oldSession = failureGate.beginSession()
        XCTAssertNotNil(failureGate.beginStop(ifSessionIs: oldSession))
        let newSession = failureGate.beginSession()
        // An old session's scoped stop must not change the current stop token or stop the successor.
        let tokenBefore = failureGate.currentStopToken()
        XCTAssertNil(failureGate.beginStop(ifSessionIs: oldSession))
        XCTAssertEqual(failureGate.currentStopToken(), tokenBefore)
        XCTAssertNotNil(failureGate.beginStop(ifSessionIs: newSession))
        XCTAssertNotEqual(failureGate.currentStopToken(), tokenBefore)

        // Combined ordering used by the provider: memory gate first, then the independent TUN
        // failure gate. While an established memory-fuse cancel is pending, a successor cannot
        // reset the failure gate because it has not passed the first boundary yet.
        let memoryGate = MemoryFuseTerminalGate()
        let failure = TunnelFailureGate()
        let firstFailure = failure.beginSession()
        let firstMemory = memoryGate.beginSession()
        XCTAssertTrue(memoryGate.bindExpectedGeneration(session: firstMemory, generation: 3))
        XCTAssertTrue(memoryGate.markStartPublished(session: firstMemory))
        let claim = memoryGate.claimTerminal(session: firstMemory, generation: 3, footprintBytes: self.mib * 47)
        XCTAssertEqual(claim?.cancelEstablishedTunnel, true)
        XCTAssertNotNil(failure.beginStop(ifSessionIs: firstFailure))
        // A second old report takes the already-claimed path and never calls the failure gate;
        // after the cancel boundary is released, the successor resets the failure session.
        XCTAssertNil(memoryGate.claimTerminal(session: firstMemory, generation: 3, footprintBytes: self.mib * 48))
        memoryGate.finishTerminalCancellation(session: firstMemory)
        let nextMemory = memoryGate.beginSession()
        let nextFailure = failure.beginSession()
        XCTAssertNotEqual(nextFailure, firstFailure)
        let nextToken = failure.currentStopToken()
        XCTAssertNil(failure.beginStop(ifSessionIs: firstFailure))
        XCTAssertEqual(failure.currentStopToken(), nextToken)
        // Task A resumes after B installed its session. Its originally captured memory session
        // still reports fused so its start checks abort; it cannot claim, stop or publish B.
        XCTAssertTrue(memoryGate.wasFused(session: firstMemory))
        XCTAssertNil(memoryGate.claimTerminal(session: firstMemory, generation: 3, footprintBytes: self.mib * 47))
        XCTAssertFalse(memoryGate.markStartPublished(session: firstMemory))
        XCTAssertTrue(memoryGate.bindExpectedGeneration(session: nextMemory, generation: 3))
        XCTAssertTrue(memoryGate.markStartPublished(session: nextMemory))
        XCTAssertTrue(memoryGate.isCurrentSession(nextMemory))
        XCTAssertFalse(memoryGate.wasFused(session: nextMemory))
    }

    func testReporterCarriesCapturedSessionAndInvalidFootprintNeverClaims() {
        let gate = MemoryFuseTerminalGate()
        let session = gate.beginSession()
        XCTAssertTrue(gate.bindExpectedGeneration(session: session, generation: 5))
        XCTAssertTrue(gate.markStartPublished(session: session))
        var seenSession: UInt64 = 0
        let reporter = MemoryFuseReporter(session: session, bindSink: { _, _ in }, sink: { reportedSession, generation, footprint in
            seenSession = reportedSession
            return gate.claimTerminal(session: reportedSession, generation: generation, footprintBytes: footprint) != nil
        })
        XCTAssertFalse(reporter.reportIOSMemoryFuse(5, 0))
        XCTAssertFalse(reporter.reportIOSMemoryFuse(5, -1))
        XCTAssertFalse(gate.isFused(session: session))
        XCTAssertTrue(reporter.reportIOSMemoryFuse(5, Int64(47 * mib)))
        XCTAssertEqual(seenSession, session)
        XCTAssertTrue(gate.isFused(session: session))
        XCTAssertFalse(reporter.reportIOSMemoryFuse(5, Int64(48 * mib)))
        gate.finishTerminalCancellation(session: session)
    }

    func testProviderStartGateKeepsSuccessorOutUntilOldStartCompletelyReleases() async {
        let gate = ProviderStartGate()
        let secondEntered = Locked(false)
        await gate.acquire()

        let second = Task {
            await gate.acquire()
            secondEntered.withLock { $0 = true }
            gate.release()
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(secondEntered.withLock { $0 },
                       "a suspended first start must finish or unwind before the second may enter")
        gate.release()
        await second.value
        XCTAssertTrue(secondEntered.withLock { $0 })

        // A completed first start released ownership normally; the next session can enter and
        // has no inherited state from the gate (it is only mutual exclusion, not a fuse record).
        await gate.acquire()
        gate.release()
    }

    func testProviderStartGateKeepsSuccessorOutUntilOldStopCleanupFinishes() async {
        let gate = ProviderStartGate()
        let nextEntered = Locked(false)
        gate.beginStopCleanup()
        let next = Task {
            await gate.acquire()
            nextEntered.withLock { $0 = true }
            gate.release()
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(nextEntered.withLock { $0 },
                       "old stop still closing its server/monitor must fence the next session")
        gate.endStopCleanup()
        await next.value
        XCTAssertTrue(nextEntered.withLock { $0 })
    }

    func testAlreadyQueuedCancelDoesNotReleaseSuccessorBeforeItReturns() async {
        let gate = MemoryFuseTerminalGate()
        let first = established(gate)
        XCTAssertNotNil(gate.claimTerminal(session: first, generation: 7, footprintBytes: 47 * mib))
        XCTAssertTrue(gate.claimQueuedCancel(session: first), "cancel starts before ordinary stop")
        gate.completeStopCleanup(session: first)

        let entered = Locked(false)
        let next = Task {
            let session = await gate.beginSessionWhenReady()
            entered.withLock { $0 = true }
            return session
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        // The stop cleanup is done, but the queued NetworkExtension cancel is still running.
        // Letting a successor enter now would let that late cancel hit the new tunnel.
        XCTAssertFalse(entered.withLock { $0 })

        gate.completeQueuedCancel(session: first)
        let nextSession = await next.value
        XCTAssertTrue(entered.withLock { $0 })
        XCTAssertEqual(nextSession, first + 1)
        XCTAssertFalse(gate.claimQueuedCancel(session: first),
                       "a retry of the old queued closure cannot claim the successor")
        XCTAssertTrue(gate.bindExpectedGeneration(session: nextSession, generation: 7))
        XCTAssertTrue(gate.markStartPublished(session: nextSession))
    }

    func testOrdinaryStopRevokesUnclaimedOldCancelAndAllowsSuccessor() async {
        let gate = MemoryFuseTerminalGate()
        let first = established(gate)
        XCTAssertNotNil(gate.claimTerminal(session: first, generation: 7, footprintBytes: 47 * mib))
        XCTAssertTrue(gate.beginStop(session: first), "user/system stop takes over before queue runs")
        gate.completeStopCleanup(session: first)
        XCTAssertFalse(gate.claimQueuedCancel(session: first),
                       "a late old queue entry must be revoked once ordinary stop completed")
        let nextSession = await gate.beginSessionWhenReady()
        XCTAssertEqual(nextSession, first + 1)
        XCTAssertTrue(gate.bindExpectedGeneration(session: nextSession, generation: 7))
        XCTAssertTrue(gate.markStartPublished(session: nextSession))
        XCTAssertNotNil(gate.claimTerminal(session: nextSession, generation: 7, footprintBytes: 48 * mib))
        XCTAssertTrue(gate.isFused(session: nextSession), "successor still has its own complete fuse")
        gate.finishTerminalCancellation(session: nextSession)
    }
}
