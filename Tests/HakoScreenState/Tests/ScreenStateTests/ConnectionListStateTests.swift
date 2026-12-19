import XCTest

@testable import Policy

/// The connection list's shared presentation rules, exercised without SwiftUI or Libbox.
///
/// The original gap: the official Connections page observes only `CommandClient.connections`,
/// while the Hako Activity page separately watches `isConnected` and calls
/// `markServiceDisconnected()`. A live subscription that ended left the official page with its old
/// rows, and an attempt that failed before the first baseline left it loading forever. The model's
/// own snapshot/generation state is now one Foundation-only value, used by the real
/// `ConnectionDataModel`, and these tests pin the transitions both entry points depend on.
final class ConnectionListStateTests: XCTestCase {
    private struct Row: Equatable {
        let id: String
        let value: Int
    }

    private func rows(_ ids: String...) -> [Row] {
        ids.map { Row(id: $0, value: 0) }
    }

    private func equalRows(_ lhs: [Row], _ rhs: [Row]) -> Bool {
        lhs == rhs
    }

    // MARK: - Loading and authoritative snapshots

    func testAnAbsentSnapshotNeitherClearsRowsNorEndsLoading() {
        var state = ConnectionListState<Row>()
        let token = state.beginObservation()

        XCTAssertTrue(state.isLoading)
        XCTAssertTrue(state.rows.isEmpty)

        XCTAssertFalse(state.receive(nil, token: token, isSameRows: equalRows))
        XCTAssertTrue(state.rows.isEmpty, "nil is absence of a result, not an empty result")
        XCTAssertTrue(state.isLoading, "the page must keep Loading... until a baseline or a failure")
    }

    func testAnAuthoritativeEmptySnapshotClearsRowsAndEndsLoading() {
        var state = ConnectionListState<Row>()
        let token = state.beginObservation()
        XCTAssertTrue(state.receive(rows("a", "b"), token: token, isSameRows: equalRows))
        XCTAssertEqual(state.rows, rows("a", "b"))
        XCTAssertFalse(state.isLoading)

        // An empty array is a real snapshot: disconnected service, or a genuine empty list.
        XCTAssertTrue(state.receive([], token: token, isSameRows: equalRows))
        XCTAssertTrue(state.rows.isEmpty)
        XCTAssertFalse(state.isLoading)
    }

    func testDisconnectBeforeTheFirstBaselineEndsLoadingAndTheNextBaselineIsAccepted() {
        var state = ConnectionListState<Row>()
        let token = state.beginObservation()

        state.markServiceDisconnected()
        XCTAssertTrue(state.rows.isEmpty)
        XCTAssertFalse(state.isLoading)

        XCTAssertTrue(state.accepts(token), "disconnecting must not retire the mounted page's observer")
        XCTAssertTrue(state.receive(rows("recovered"), token: token, isSameRows: equalRows))
        XCTAssertEqual(state.rows, rows("recovered"))
        XCTAssertFalse(state.isLoading)
    }

    func testDisconnectClearsRowsAndRecoveryReplacesThemOnTheSameObservation() {
        var state = ConnectionListState<Row>()
        let token = state.beginObservation()
        _ = state.receive(rows("old"), token: token, isSameRows: equalRows)

        state.markServiceDisconnected()
        XCTAssertTrue(state.rows.isEmpty, "the official page must not keep rows from the dead service")
        XCTAssertFalse(state.isLoading)
        XCTAssertTrue(state.accepts(token))

        XCTAssertTrue(state.receive(rows("new"), token: token, isSameRows: equalRows))
        XCTAssertEqual(state.rows, rows("new"))
        XCTAssertFalse(state.isLoading)
    }

    // MARK: - Observation leases / late completion

    func testSnapshotFromASupersededObservationIsIgnored() {
        var state = ConnectionListState<Row>()
        let first = state.beginObservation()
        _ = state.receive(rows("old"), token: first, isSameRows: equalRows)

        let second = state.beginObservation()
        XCTAssertFalse(state.accepts(first))
        XCTAssertFalse(
            state.receive(rows("late-old-task"), token: first, isSameRows: equalRows),
            "a late completion from the old task must not overwrite the new generation"
        )
        XCTAssertEqual(state.rows, rows("old"))
        XCTAssertFalse(state.isLoading)

        XCTAssertTrue(state.receive(rows("fresh"), token: second, isSameRows: equalRows))
        XCTAssertEqual(state.rows, rows("fresh"))
    }

    func testOldTaskFinishingLateCannotRetireTheNewTaskLease() {
        var state = ConnectionListState<Row>()
        let first = state.beginObservation()
        let second = state.beginObservation()

        state.endObservation(first)
        XCTAssertTrue(state.accepts(second), "the old task's defer must not invalidate its successor")
        XCTAssertTrue(state.receive(rows("new"), token: second, isSameRows: equalRows))
        XCTAssertEqual(state.rows, rows("new"))
    }

    func testEndingTheCurrentObservationRetiresItsLeaseAndANewObservationCanPublish() {
        var state = ConnectionListState<Row>()
        let first = state.beginObservation()
        _ = state.receive(rows("first"), token: first, isSameRows: equalRows)

        state.endObservation(first)
        XCTAssertFalse(state.accepts(first))
        XCTAssertFalse(state.receive(rows("late"), token: first, isSameRows: equalRows))
        XCTAssertEqual(state.rows, rows("first"))

        let second = state.beginObservation()
        XCTAssertTrue(state.receive(rows("second"), token: second, isSameRows: equalRows))
        XCTAssertEqual(state.rows, rows("second"))
    }

    /// View disappears (its `.task` ends) and the same model is observed again after the view
    /// switches back. Neither the old lease nor a completion it delivers later may win.
    func testViewDisappearAndReappearAfterSwitchDoesNotLetTheOldLeaseWrite() {
        var state = ConnectionListState<Row>()
        let oldView = state.beginObservation()
        _ = state.receive(rows("before-disappear"), token: oldView, isSameRows: equalRows)

        state.endObservation(oldView)
        let newView = state.beginObservation()
        _ = state.receive(rows("new-baseline"), token: newView, isSameRows: equalRows)

        XCTAssertFalse(state.accepts(oldView))
        XCTAssertFalse(state.receive(rows("stale"), token: oldView, isSameRows: equalRows))
        XCTAssertEqual(state.rows, rows("new-baseline"))
        XCTAssertTrue(state.accepts(newView))
    }

    // MARK: - Fixture path used by the screenshot mode

    func testFixtureRowsEndLoadingWithoutAnObservation() {
        var state = ConnectionListState<Row>()
        state.replaceRows(rows("fixture"))
        XCTAssertTrue(state.isLoading)
        state.finishLoading()
        XCTAssertFalse(state.isLoading)
        XCTAssertEqual(state.rows, rows("fixture"))
    }
}
