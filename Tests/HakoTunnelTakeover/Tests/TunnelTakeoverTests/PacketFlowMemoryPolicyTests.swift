import Foundation
import XCTest

@testable import Policy

/// Pure M09 S3 memory-gate contract for the fallback bridge. These assertions need no
/// NetworkExtension; the Darwin bridge applies the same PacketFlowMemoryState on its serial
/// queue. Platform-header availability is not an Apple runtime test.
final class PacketFlowMemoryPolicyTests: XCTestCase {
    private let base = PacketFlowBudget(maxPendingPackets: 64, maxPendingBytes: 64 * 1024)

    func testPolicyCanOnlyTightenTheConfiguredBudget() {
        let tighter = PacketFlowMemoryPolicy(
            generation: 1,
            version: 1,
            freezeReads: true,
            maxPendingPackets: 16,
            maxPendingBytes: 8 * 1024
        )
        XCTAssertTrue(tighter.isValid)
        let reduced = tighter.effectiveBudget(from: base)
        XCTAssertEqual(reduced.maxPendingPackets, 16)
        XCTAssertEqual(reduced.maxPendingBytes, 8 * 1024)

        let wider = PacketFlowMemoryPolicy(
            generation: 1,
            version: 2,
            maxPendingPackets: 10_000,
            maxPendingBytes: 100 * 1024 * 1024
        )
        let clamped = wider.effectiveBudget(from: base)
        XCTAssertEqual(clamped.maxPendingPackets, 64)
        XCTAssertEqual(clamped.maxPendingBytes, 64 * 1024)
    }

    func testFreezeOnlyPolicyKeepsTheConfiguredCaps() {
        let policy = PacketFlowMemoryPolicy(generation: 4, version: 9, freezeReads: true)
        XCTAssertTrue(policy.isValid)
        let effective = policy.effectiveBudget(from: base)
        XCTAssertEqual(effective.maxPendingPackets, base.maxPendingPackets)
        XCTAssertEqual(effective.maxPendingBytes, base.maxPendingBytes)
    }

    func testZeroGenerationOrVersionAndInvalidCapsAreRejected() {
        XCTAssertFalse(PacketFlowMemoryPolicy(generation: 0, version: 1).isValid)
        XCTAssertFalse(PacketFlowMemoryPolicy(generation: 1, version: 0).isValid)
        XCTAssertFalse(PacketFlowMemoryPolicy(generation: 1, version: 1, maxPendingPackets: 0).isValid)
        XCTAssertFalse(PacketFlowMemoryPolicy(generation: 1, version: 1, maxPendingBytes: 1).isValid)
    }

    func testStateAppliesNewerVersionAndRejectsStaleOrEqualPayloadRewrite() {
        var state = PacketFlowMemoryState()
        let first = PacketFlowMemoryPolicy(
            generation: 7, version: 5, freezeReads: true,
            maxPendingPackets: 16, maxPendingBytes: 8 * 1024
        )
        let firstResult = state.apply(first, baseBudget: base, bridgeGeneration: 3)
        XCTAssertTrue(firstResult.accepted)
        XCTAssertTrue(firstResult.applied)
        XCTAssertEqual(firstResult.reason, .applied)
        XCTAssertEqual(state.appliedGeneration, 7)
        XCTAssertEqual(state.appliedVersion, 5)
        XCTAssertTrue(state.freezeReads)
        XCTAssertEqual(state.effectiveBudget(baseBudget: base).maxPendingPackets, 16)

        // Same (generation, version) with a different payload is not a new grant.
        let rewrite = PacketFlowMemoryPolicy(generation: 7, version: 5, freezeReads: false)
        let rewriteResult = state.apply(rewrite, baseBudget: base, bridgeGeneration: 3)
        XCTAssertTrue(rewriteResult.accepted)
        XCTAssertEqual(rewriteResult.reason, .unchanged)
        XCTAssertTrue(state.freezeReads, "an equal version must not undo the applied freeze")
        XCTAssertEqual(state.effectiveBudget(baseBudget: base).maxPendingPackets, 16)

        let older = PacketFlowMemoryPolicy(generation: 7, version: 4, freezeReads: false)
        let staleResult = state.apply(older, baseBudget: base, bridgeGeneration: 3)
        XCTAssertFalse(staleResult.accepted)
        XCTAssertEqual(staleResult.reason, .staleVersion)
        XCTAssertTrue(state.freezeReads, "an older version must not undo the applied freeze")

        let next = PacketFlowMemoryPolicy(generation: 7, version: 6, freezeReads: false)
        let nextResult = state.apply(next, baseBudget: base, bridgeGeneration: 3)
        XCTAssertTrue(nextResult.accepted)
        XCTAssertEqual(nextResult.reason, .applied)
        XCTAssertFalse(state.freezeReads)
        XCTAssertEqual(state.effectiveBudget(baseBudget: base).maxPendingPackets, base.maxPendingPackets)
    }

    func testGenerationReplacementStartsANewVersionEpochAndOldGenerationCannotReturn() {
        var state = PacketFlowMemoryState()
        let first = PacketFlowMemoryPolicy(generation: 8, version: 12, freezeReads: true)
        XCTAssertTrue(state.apply(first, baseBudget: base, bridgeGeneration: 1).applied)

        let newOwner = PacketFlowMemoryPolicy(generation: 9, version: 1, freezeReads: false, maxPendingPackets: 8)
        let accepted = state.apply(newOwner, baseBudget: base, bridgeGeneration: 2)
        XCTAssertTrue(accepted.accepted)
        XCTAssertEqual(accepted.reason, .applied)
        XCTAssertEqual(state.appliedGeneration, 9)
        XCTAssertEqual(state.appliedVersion, 1)
        XCTAssertEqual(state.effectiveBudget(baseBudget: base).maxPendingPackets, 8)

        let oldOwnerHighVersion = PacketFlowMemoryPolicy(generation: 8, version: 999, freezeReads: true)
        let rejected = state.apply(oldOwnerHighVersion, baseBudget: base, bridgeGeneration: 2)
        XCTAssertFalse(rejected.accepted)
        XCTAssertEqual(rejected.reason, .staleGeneration)
        XCTAssertEqual(state.appliedGeneration, 9)
        XCTAssertFalse(state.freezeReads)

        let invalid = PacketFlowMemoryPolicy(generation: 9, version: 2, maxPendingPackets: -1)
        XCTAssertEqual(state.apply(invalid, baseBudget: base, bridgeGeneration: 2).reason, .invalidPolicy)
        XCTAssertEqual(state.appliedVersion, 1, "an invalid offer cannot mutate applied state")
    }

    func testResetReleasesFreezeAndTightenedCaps() {
        var state = PacketFlowMemoryState()
        let policy = PacketFlowMemoryPolicy(
            generation: 1, version: 1, freezeReads: true,
            maxPendingPackets: 4, maxPendingBytes: 4 * 1024
        )
        XCTAssertTrue(state.apply(policy, baseBudget: base, bridgeGeneration: 1).applied)
        state.reset()
        XCTAssertFalse(state.freezeReads)
        XCTAssertEqual(state.appliedGeneration, 0)
        XCTAssertEqual(state.appliedVersion, 0)
        let restored = state.effectiveBudget(baseBudget: base)
        XCTAssertEqual(restored.maxPendingPackets, base.maxPendingPackets)
        XCTAssertEqual(restored.maxPendingBytes, base.maxPendingBytes)
    }

    func testStaleOwnerRetireCannotClearSuccessorAndCurrentRetireUnfreezes() {
        var state = PacketFlowMemoryState()
        let first = PacketFlowMemoryPolicy(generation: 11, version: 2, freezeReads: true, maxPendingPackets: 8)
        XCTAssertTrue(state.apply(first, baseBudget: base, bridgeGeneration: 5).applied)
        XCTAssertNil(state.retire(generation: 10, bridgeGeneration: 5),
                     "a delayed retire for the retired owner cannot clear its successor")
        XCTAssertTrue(state.freezeReads)
        XCTAssertEqual(state.effectiveBudget(baseBudget: base).maxPendingPackets, 8)

        let retired = state.retire(generation: 11, bridgeGeneration: 5)
        XCTAssertEqual(retired?.reason, .retired)
        XCTAssertEqual(retired?.policyGeneration, 11)
        XCTAssertTrue(retired?.applied ?? false)
        XCTAssertFalse(state.freezeReads)
        XCTAssertEqual(state.effectiveBudget(baseBudget: base).maxPendingPackets, base.maxPendingPackets)
        XCTAssertNil(state.retire(generation: 11, bridgeGeneration: 5), "retire is one-shot")
    }
}
