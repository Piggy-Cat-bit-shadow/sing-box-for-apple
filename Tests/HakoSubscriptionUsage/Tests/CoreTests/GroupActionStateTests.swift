import Core
import XCTest

final class GroupActionStateTests: XCTestCase {
    func testOldLatencyCompletionCannotClearANewTestAfterReconnect() {
        var tracker = LatencyTestTracker()
        let oldToken = tracker.beginItem("node-a")
        XCTAssertEqual(tracker.testingItems, ["node-a"])

        tracker.resetForNewConnection()
        let newToken = tracker.beginItem("node-a")
        XCTAssertEqual(tracker.testingItems, ["node-a"])

        tracker.endItem("node-a", token: oldToken)
        XCTAssertEqual(tracker.testingItems, ["node-a"], "the old completion must not clear the new test")

        tracker.endItem("node-a", token: newToken)
        XCTAssertTrue(tracker.testingItems.isEmpty)
    }

    func testGroupSweepCountsMembersAndKeepsOverlapUntilLastCompletion() {
        var tracker = LatencyTestTracker()
        let groupToken = tracker.beginGroup("group", members: ["a", "b"])
        let itemToken = tracker.beginItem("a")
        XCTAssertEqual(tracker.testingGroups, ["group"])
        XCTAssertEqual(tracker.testingItems, ["a", "b"])

        tracker.endItem("a", token: itemToken)
        XCTAssertEqual(tracker.testingItems, ["a", "b"])
        tracker.endGroup("group", members: ["a", "b"], token: groupToken)
        XCTAssertTrue(tracker.testingGroups.isEmpty)
        XCTAssertTrue(tracker.testingItems.isEmpty)
    }

    func testFirstExpandFailureCannotClearTheThirdRequest() {
        var tracker = GroupExpandRequestTracker()
        let first = tracker.begin(groupTag: "group", isExpand: true)
        let second = tracker.begin(groupTag: "group", isExpand: false)
        let third = tracker.begin(groupTag: "group", isExpand: true)

        XCTAssertFalse(tracker.fail(requestID: first, groupTag: "group"))
        XCTAssertEqual(tracker.pendingRequest(for: "group")?.requestID, third)
        XCTAssertFalse(tracker.fail(requestID: second, groupTag: "group"))
        XCTAssertEqual(tracker.pendingRequest(for: "group")?.requestID, third)
        XCTAssertTrue(tracker.fail(requestID: third, groupTag: "group"))
        XCTAssertNil(tracker.pendingRequest(for: "group"))
    }

    func testExpandStreamConfirmationRemovesOnlyMatchingPendingValue() {
        var tracker = GroupExpandRequestTracker()
        _ = tracker.begin(groupTag: "group", isExpand: true)
        XCTAssertFalse(tracker.confirmFromStream(groupTag: "group", isExpand: false))
        XCTAssertNotNil(tracker.pendingRequest(for: "group"))
        XCTAssertTrue(tracker.confirmFromStream(groupTag: "group", isExpand: true))
        XCTAssertNil(tracker.pendingRequest(for: "group"))
    }
}
