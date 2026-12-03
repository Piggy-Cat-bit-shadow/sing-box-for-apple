import Foundation
import XCTest

@testable import Policy

/// HK-P2-03 / HK-P2-03-R2: Debug acceptance start options must not survive the start that used
/// them, and they must only ever come from that call's explicit options.
///
/// The defect: `startTunnel` persisted the whole effective start-options dictionary and a later
/// `startTunnel(options: nil)` read it back. Once a Debug run passed
/// `injectTunnelFailureAfterSeconds` or `forcePacketFlowFallback`, every later option-less start
/// re-armed the failure injection or forced the PacketFlow fallback.
///
/// R2 found that the first fix read the Debug values from the merged `effectiveOptions` *before*
/// stripping the dictionary, so an old snapshot still polluted the very start that read it. The
/// production order is now: (1) read the Debug values from the explicit options of this call,
/// (2) resolve/strip both sides, (3) store/persist the stripped result. `ExtensionStartOptions`
/// owns both steps so these tests drive the same functions in the same order the provider does:
/// `decode` (the load) -> `resolve` (the merge) and `explicitDebugOptions` (the arming).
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

    /// The R2 vector, driven through the production resolution: an old snapshot still containing
    /// the keys is decoded (the load) and resolved (the merge) - and neither the effective options
    /// nor the explicit Debug values end up armed.
    func testTheProductionResolutionScrubsAnOldSnapshot() throws {
        let oldSnapshot = try ExtensionStartOptions.encode([
            "configContent": "old" as NSString,
            "forcePacketFlowFallback": NSNumber(value: true),
            "injectTunnelFailureAfterSeconds": NSNumber(value: 30),
        ])
        let persisted = try ExtensionStartOptions.decode(oldSnapshot)
        let effective = ExtensionStartOptions.resolve(explicit: nil, persisted: persisted)
        for key in debugKeys {
            XCTAssertNil(effective[key], "\(key) must not survive the production resolution")
        }
        XCTAssertEqual(effective["configContent"] as? String, "old")
        let armed = ExtensionStartOptions.explicitDebugOptions(nil)
        XCTAssertFalse(armed.forcePacketFlowFallback, "a snapshot value must not arm the forced fallback")
        XCTAssertEqual(armed.injectTunnelFailureAfterSeconds, 0, "a snapshot value must not arm the injection")
    }

    /// The same order with explicit options that do not carry the keys: the snapshot's values are
    /// stripped before the merge and can never become effective.
    func testPersistedDebugValuesCannotBecomeEffective() throws {
        let persisted = try ExtensionStartOptions.decode(ExtensionStartOptions.encode([
            "configContent": "old" as NSString,
            "forcePacketFlowFallback": NSNumber(value: true),
            "injectTunnelFailureAfterSeconds": NSNumber(value: 30),
        ]))
        let explicit: [String: NSObject] = ["systemProxyEnabled": NSNumber(value: false)]
        let effective = ExtensionStartOptions.resolve(explicit: explicit, persisted: persisted)
        XCTAssertNil(effective["forcePacketFlowFallback"])
        XCTAssertNil(effective["injectTunnelFailureAfterSeconds"])
        XCTAssertEqual(effective["configContent"] as? String, "old")
        XCTAssertEqual((effective["systemProxyEnabled"] as? NSNumber)?.boolValue, false)

        let armed = ExtensionStartOptions.explicitDebugOptions(explicit)
        XCTAssertFalse(armed.forcePacketFlowFallback)
        XCTAssertEqual(armed.injectTunnelFailureAfterSeconds, 0)
    }

    /// Explicit values are honored for THIS call, and the options that are stored/persisted are
    /// still stripped.
    func testExplicitDebugValuesAreArmedForThisCallButNotStored() {
        let explicit: [String: NSObject] = [
            "configContent": "new" as NSString,
            "forcePacketFlowFallback": NSNumber(value: true),
            "injectTunnelFailureAfterSeconds": NSNumber(value: 5),
        ]
        let armed = ExtensionStartOptions.explicitDebugOptions(explicit)
        XCTAssertTrue(armed.forcePacketFlowFallback)
        XCTAssertEqual(armed.injectTunnelFailureAfterSeconds, 5)

        let effective = ExtensionStartOptions.resolve(explicit: explicit, persisted: ["systemProxyEnabled": NSNumber(value: true)])
        for key in debugKeys {
            XCTAssertNil(effective[key], "\(key) must not be stored or persisted")
        }
        let decoded = try? ExtensionStartOptions.decode(ExtensionStartOptions.encode(effective))
        for key in debugKeys {
            XCTAssertNil(decoded?[key], "\(key) must not survive the persisted snapshot")
        }
    }

    /// An explicit dictionary without `configContent` merges over the snapshot (the old behaviour)
    /// and the merge itself strips both sides.
    func testExplicitOptionsMergeOverTheSnapshotWithBothSidesStripped() throws {
        let persisted = try ExtensionStartOptions.decode(ExtensionStartOptions.encode([
            "configContent": "old" as NSString,
            "systemProxyEnabled": NSNumber(value: true),
            "forcePacketFlowFallback": NSNumber(value: true),
        ]))
        let explicit: [String: NSObject] = [
            "systemProxyEnabled": NSNumber(value: false),
            "injectTunnelFailureAfterSeconds": NSNumber(value: 9),
        ]
        let effective = ExtensionStartOptions.resolve(explicit: explicit, persisted: persisted)
        XCTAssertEqual(effective["configContent"] as? String, "old")
        XCTAssertEqual((effective["systemProxyEnabled"] as? NSNumber)?.boolValue, false, "explicit wins")
        for key in debugKeys {
            XCTAssertNil(effective[key])
        }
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
