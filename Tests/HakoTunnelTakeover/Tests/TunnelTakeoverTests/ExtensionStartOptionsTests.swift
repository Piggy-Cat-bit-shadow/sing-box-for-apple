import Foundation
import XCTest

@testable import Policy

/// HK-P2-03: Debug acceptance start options must not survive the start that used them.
///
/// The defect: `startTunnel` persists the whole effective start-options dictionary and a later
/// `startTunnel(options: nil)` reads it back. Once a Debug run passed
/// `injectTunnelFailureAfterSeconds` or `forcePacketFlowFallback`, every later option-less start
/// re-armed the failure injection or forced the PacketFlow fallback.
///
/// The policy is `ExtensionStartOptions.debugOptions(in:)` (read once, from the explicit options of
/// this call) plus `withoutDebugOptions(_:)` (what may be stored or persisted). The provider applies
/// the second before `applyStartOptions` and `persistStartOptions`; these tests pin the data rule
/// independently of the provider.
final class ExtensionStartOptionsTests: XCTestCase {
    private let debugKeys = ["forcePacketFlowFallback", "injectTunnelFailureAfterSeconds"]

    func testTheDebugKeySetIsTheTwoAcceptanceSwitches() {
        XCTAssertEqual(ExtensionStartOptions.debugOnlyKeys, Set(debugKeys))
    }

    func testDebugOptionsAreReadFromTheDictionary() {
        let options: [String: NSObject] = [
            "forcePacketFlowFallback": NSNumber(value: true),
            "injectTunnelFailureAfterSeconds": NSNumber(value: 2.5),
        ]
        let debug = ExtensionStartOptions.debugOptions(in: options)
        XCTAssertTrue(debug.forcePacketFlowFallback)
        XCTAssertEqual(debug.injectTunnelFailureAfterSeconds, 2.5)
    }

    func testAMissingDebugKeyMeansOff() {
        let debug = ExtensionStartOptions.debugOptions(in: ["configContent": "x" as NSString])
        XCTAssertFalse(debug.forcePacketFlowFallback)
        XCTAssertEqual(debug.injectTunnelFailureAfterSeconds, 0)
    }

    /// The counterexample's vector: what the provider writes to the snapshot must not carry either
    /// key, so a `startTunnel(options: nil)` that reads it back cannot re-arm them.
    func testThePersistedSnapshotCannotCarryDebugOptions() throws {
        let options: [String: NSObject] = [
            "configContent": "x" as NSString,
            "requestID": "r1" as NSString,
            "forcePacketFlowFallback": NSNumber(value: true),
            "injectTunnelFailureAfterSeconds": NSNumber(value: 5),
        ]
        let persisted = ExtensionStartOptions.withoutDebugOptions(options)
        let decoded = try ExtensionStartOptions.decode(ExtensionStartOptions.encode(persisted))
        for key in debugKeys {
            XCTAssertNil(decoded[key], "\(key) must not survive into the persisted snapshot")
        }
        XCTAssertEqual(decoded["configContent"] as? String, "x")
        XCTAssertEqual(decoded["requestID"] as? String, "r1")
    }

    /// A snapshot written by an older build may still contain the keys. Reading it scrubs them, and
    /// the next write cannot put them back.
    func testAnOldSnapshotIsScrubbedWhenRead() throws {
        let oldSnapshot = try ExtensionStartOptions.encode([
            "configContent": "old" as NSString,
            "injectTunnelFailureAfterSeconds": NSNumber(value: 30),
        ])
        let scrubbed = ExtensionStartOptions.withoutDebugOptions(try ExtensionStartOptions.decode(oldSnapshot))
        XCTAssertNil(scrubbed["injectTunnelFailureAfterSeconds"])
        let rewritten = try ExtensionStartOptions.decode(ExtensionStartOptions.encode(scrubbed))
        XCTAssertNil(rewritten["injectTunnelFailureAfterSeconds"])
    }

    func testOrdinaryOptionsAreReturnedUnchanged() {
        let options: [String: NSObject] = [
            "configContent": "x" as NSString,
            "systemProxyEnabled": NSNumber(value: true),
        ]
        let filtered = ExtensionStartOptions.withoutDebugOptions(options)
        XCTAssertEqual(filtered.count, options.count)
        XCTAssertEqual(filtered["configContent"] as? String, "x")
        XCTAssertEqual((filtered["systemProxyEnabled"] as? NSNumber)?.boolValue, true)
    }

    func testStrippingIsIdempotentAndKeepsAnEmptyDictionaryEmpty() {
        let once = ExtensionStartOptions.withoutDebugOptions(["forcePacketFlowFallback": NSNumber(value: true)])
        XCTAssertTrue(once.isEmpty)
        XCTAssertTrue(ExtensionStartOptions.withoutDebugOptions(once).isEmpty)
    }

    /// A reload request is a different entry point but the same rule: its Debug keys are removed
    /// before the candidate can be stored in `tunnelOptions` or persisted.
    func testAReloadRequestIsScrubbedBeforeItIsStored() {
        let reload: [String: NSObject] = [
            "configContent": "candidate" as NSString,
            "forcePacketFlowFallback": NSNumber(value: true),
            "injectTunnelFailureAfterSeconds": NSNumber(value: 1),
        ]
        let stored = ExtensionStartOptions.withoutDebugOptions(reload)
        XCTAssertNil(stored["forcePacketFlowFallback"])
        XCTAssertNil(stored["injectTunnelFailureAfterSeconds"])
        XCTAssertEqual(ExtensionStartOptions.debugOptions(in: stored).forcePacketFlowFallback, false)
        XCTAssertEqual(ExtensionStartOptions.debugOptions(in: stored).injectTunnelFailureAfterSeconds, 0)
    }
}
