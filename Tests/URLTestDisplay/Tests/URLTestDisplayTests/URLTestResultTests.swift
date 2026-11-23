import XCTest

@testable import Display

final class URLTestResultTests: XCTestCase {
    private func result(delay: UInt16, at seconds: TimeInterval) -> URLTestResult {
        URLTestResult(delay: delay, completedAt: Date(timeIntervalSince1970: seconds))
    }

    /// 0/0: never probed. The existing untested placeholder is what the views keep drawing.
    func testNeverTestedHasNoResult() {
        let untested = result(delay: 0, at: 0)
        XCTAssertFalse(untested.hasResult)
        XCTAssertFalse(untested.isTimeout)
        XCTAssertNil(untested.localizedResultText)
        XCTAssertEqual(untested.tone, .untested)
    }

    /// 0/time: a genuine failure. This is the state the feature exists for, and the previous
    /// "delay > 0" checks rendered it as nothing at all.
    func testZeroDelayWithACompletionTimeIsATimeout() {
        let timeout = result(delay: 0, at: 1_700_000_000)
        XCTAssertTrue(timeout.hasResult)
        XCTAssertTrue(timeout.isTimeout)
        XCTAssertNotNil(timeout.localizedResultText)
        XCTAssertNotEqual(timeout.localizedResultText, "0ms")
        XCTAssertEqual(timeout.tone, .timeout)
    }

    /// delay/time: a success still shows its delay in the same shape it always did.
    func testPositiveDelayWithACompletionTimeIsASuccess() {
        let success = result(delay: 123, at: 1_700_000_000)
        XCTAssertTrue(success.hasResult)
        XCTAssertFalse(success.isTimeout)
        XCTAssertEqual(success.localizedResultText, "123ms")
        XCTAssertEqual(success.tone, .good)
    }

    /// A positive delay is itself proof of a measurement. The kernel writes the pair together, so
    /// this state comes from an older producer or a hand-built fixture - but rendering it as
    /// "never tested" would hide a delay the user already paid for, and Dashboard/Desktop render
    /// the very same two fields as a success. Tested, not a timeout, and the delay is shown.
    func testAPositiveDelayWithoutATimeStillShowsTheDelay() {
        let stale = result(delay: 123, at: 0)
        XCTAssertTrue(stale.hasResult)
        XCTAssertFalse(stale.isTimeout)
        XCTAssertEqual(stale.localizedResultText, "123ms")
        XCTAssertEqual(stale.tone, .good)
    }

    /// The installed test packages have no catalog in their bundle, so the timeout text is the key
    /// itself here. What the test can prove is that a failure is not rendered as a delay.
    func testTimeoutTextIsNotADelay() {
        for seconds in [0.5, 1, 1_700_000_000] {
            let timeout = result(delay: 0, at: seconds)
            XCTAssertTrue(timeout.isTimeout)
            XCTAssertFalse(timeout.localizedResultText?.hasSuffix("ms") == true)
        }
    }

    /// The colour thresholds are the design's, moved out of the two former copies. The boundaries
    /// are inclusive at 800 and 1500, matching the previous switches exactly.
    func testTheToneBoundaries() {
        XCTAssertEqual(result(delay: 799, at: 1).tone, .good)
        XCTAssertEqual(result(delay: 800, at: 1).tone, .medium)
        XCTAssertEqual(result(delay: 1499, at: 1).tone, .medium)
        XCTAssertEqual(result(delay: 1500, at: 1).tone, .bad)
        XCTAssertEqual(result(delay: UInt16.max, at: 1).tone, .bad)
    }

    /// A raw time of 0 is the Unix epoch, not "no date"; anything after it is a tested result.
    func testTheEpochIsTheBoundaryNotTheDatesExistence() {
        XCTAssertFalse(result(delay: 0, at: 0).hasResult)
        XCTAssertTrue(result(delay: 0, at: 0.5).hasResult)
        XCTAssertEqual(result(delay: 0, at: 0).tone, .untested)
        XCTAssertEqual(result(delay: 0, at: 0.5).tone, .timeout)
    }
}
