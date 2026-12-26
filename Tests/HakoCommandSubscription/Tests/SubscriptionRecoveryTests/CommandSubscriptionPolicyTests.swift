import Policy
import XCTest

/// Lifecycle and cadence decisions. These are deliberately driven without UIKit or Libbox: the
/// thin adapters in `CommandClient` and the traffic cards only carry these decisions to the
/// transport and the view hierarchy.
final class CommandSubscriptionPolicyTests: XCTestCase {
    private func activeRecovery() -> CommandSubscriptionRecovery {
        var recovery = CommandSubscriptionRecovery()
        recovery.connectionRequested()
        recovery.connectionEstablished()
        return recovery
    }

    // MARK: - Foreground cadence

    func testOrdinaryForegroundUsesThreeSeconds() {
        let recovery = activeRecovery()
        XCTAssertEqual(recovery.cadence, .ordinary)
        XCTAssertEqual(recovery.statusIntervalNanoseconds, 3_000_000_000)
    }

    func testLiveTrafficLeaseSelectsOneSecondAndReleaseRestoresOrdinary() {
        var recovery = activeRecovery()
        let lease = recovery.acquireLiveTrafficLease()
        XCTAssertTrue(recovery.hasLiveTrafficDemand)
        XCTAssertEqual(recovery.cadence, .liveTraffic)
        XCTAssertEqual(recovery.statusIntervalNanoseconds, 1_000_000_000)

        XCTAssertTrue(recovery.releaseLiveTrafficLease(lease))
        XCTAssertFalse(recovery.hasLiveTrafficDemand)
        XCTAssertEqual(recovery.cadence, .ordinary)
        XCTAssertEqual(recovery.statusIntervalNanoseconds, 3_000_000_000)
    }

    func testBackgroundHasNoConnectionOrIntervalAndRetainsWantedLiveDemand() {
        var recovery = activeRecovery()
        let lease = recovery.acquireLiveTrafficLease()

        recovery.suspend()
        XCTAssertTrue(recovery.wantsConnection)
        XCTAssertTrue(recovery.hasLiveTrafficDemand)
        XCTAssertEqual(recovery.cadence, .inactive)
        XCTAssertNil(recovery.statusIntervalNanoseconds)
        XCTAssertFalse(
            recovery.recoverIfNeeded(wasLive: true),
            "a parked subscription must not reconnect until the foreground path resumes it"
        )

        recovery.resume()
        XCTAssertEqual(recovery.cadence, .liveTraffic)
        XCTAssertEqual(recovery.statusIntervalNanoseconds, 1_000_000_000)
        XCTAssertTrue(recovery.releaseLiveTrafficLease(lease))
        XCTAssertEqual(recovery.cadence, .ordinary)
    }

    // MARK: - Notification idempotence and explicit teardown

    func testRepeatedBackgroundAndForegroundNotificationsAreIdempotent() {
        var recovery = activeRecovery()
        _ = recovery.acquireLiveTrafficLease()

        recovery.suspend()
        let parked = recovery
        recovery.suspend()
        XCTAssertEqual(recovery, parked)
        XCTAssertEqual(recovery.cadence, .inactive)

        recovery.resume()
        let active = recovery
        recovery.resume()
        XCTAssertEqual(recovery, active)
        XCTAssertEqual(recovery.cadence, .liveTraffic)
    }

    func testExplicitDisconnectWhileParkedDoesNotResurrectOnResume() {
        var recovery = activeRecovery()
        _ = recovery.acquireLiveTrafficLease()
        recovery.suspend()
        recovery.teardownRequested()

        XCTAssertFalse(recovery.wantsConnection)
        XCTAssertFalse(recovery.isSuspended)
        XCTAssertEqual(recovery.cadence, .inactive)
        XCTAssertNil(recovery.statusIntervalNanoseconds)

        recovery.resume()
        XCTAssertFalse(recovery.wantsConnection)
        XCTAssertEqual(recovery.cadence, .inactive)
        XCTAssertNil(recovery.statusIntervalNanoseconds)

        // A later explicit connect while the traffic card is still visible may use the live cadence.
        recovery.connectionRequested()
        XCTAssertEqual(recovery.cadence, .liveTraffic)
    }

    func testConnectRequestWhileSuspendedIsRememberedForResume() {
        var recovery = CommandSubscriptionRecovery()
        recovery.suspend()
        recovery.connectionRequested()

        XCTAssertTrue(recovery.wantsConnection)
        XCTAssertFalse(recovery.acceptsConnect(isConnected: false, isConnecting: false))
        XCTAssertEqual(recovery.cadence, .inactive)

        recovery.resume()
        XCTAssertEqual(recovery.cadence, .ordinary)
        XCTAssertEqual(recovery.statusIntervalNanoseconds, CommandSubscriptionCadence.ordinaryIntervalNanoseconds)
    }

    // MARK: - View-owned leases

    func testTwoCardsHoldLiveCadenceUntilTheLastLeaseIsReleased() {
        var recovery = activeRecovery()
        let upload = recovery.acquireLiveTrafficLease()
        let download = recovery.acquireLiveTrafficLease()
        XCTAssertNotEqual(upload, download)

        XCTAssertTrue(recovery.releaseLiveTrafficLease(upload))
        XCTAssertFalse(recovery.releaseLiveTrafficLease(upload), "a duplicate release is a no-op")
        XCTAssertEqual(recovery.cadence, .liveTraffic, "the other traffic card still needs live demand")

        XCTAssertTrue(recovery.releaseLiveTrafficLease(download))
        XCTAssertEqual(recovery.cadence, .ordinary)
        XCTAssertFalse(recovery.releaseLiveTrafficLease(download))
    }

    func testRepeatedViewAppearancesReleaseWithoutLeakingDemand() {
        var recovery = activeRecovery()

        for _ in 0 ..< 100 {
            let lease = recovery.acquireLiveTrafficLease()
            XCTAssertEqual(recovery.cadence, .liveTraffic)
            XCTAssertTrue(recovery.releaseLiveTrafficLease(lease))
        }

        XCTAssertFalse(recovery.hasLiveTrafficDemand)
        XCTAssertEqual(recovery.cadence, .ordinary)
        XCTAssertEqual(recovery.statusIntervalNanoseconds, 3_000_000_000)
    }

    func testLeaseWithoutAForegroundSubscriptionCannotStartAConnection() {
        var recovery = CommandSubscriptionRecovery()
        let lease = recovery.acquireLiveTrafficLease()
        XCTAssertEqual(recovery.cadence, .inactive)
        XCTAssertNil(recovery.statusIntervalNanoseconds)

        recovery.connectionRequested()
        XCTAssertEqual(recovery.cadence, .liveTraffic)
        recovery.suspend()
        XCTAssertEqual(recovery.cadence, .inactive)
        recovery.resume()
        XCTAssertEqual(recovery.cadence, .liveTraffic)
        XCTAssertTrue(recovery.releaseLiveTrafficLease(lease))
        XCTAssertEqual(recovery.cadence, .ordinary)
    }
}
