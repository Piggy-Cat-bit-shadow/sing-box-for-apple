import Foundation

/// The newest completed URL test's outcome for one node, derived from the two wire fields that
/// describe it.
///
/// `OutboundGroupItem.urlTestDelay` (milliseconds) and `OutboundGroupItem.urlTestTime` (Unix
/// seconds) are written as a pair by the daemon, and the pair carries three states:
///
/// | delay | time | meaning |
/// | --- | --- | --- |
/// | > 0 | > 0 | the last probe succeeded; show the delay |
/// | 0 | > 0 | the last probe genuinely failed; show a timeout |
/// | 0 | 0 | never tested; show the untested placeholder |
///
/// # Why the time is the test, not the delay
///
/// A raw time of 0 becomes the Unix epoch in a `Date`, and the `Date` always exists, so neither
/// "the date is there" nor "the delay is positive" can tell a never-tested node from a failed one.
/// `hasResult` is `urlTestTime.timeIntervalSince1970 > 0`; only then does a zero delay mean a
/// failure rather than an absence.
///
/// # Why the tone lives here
///
/// Every surface used to compare the delay against its own thresholds - a positive-delay check in
/// the views and a second switch in the macOS menu. The colour decision is part of the result, so
/// it is made once here and the views only map a tone to their palette.
public struct URLTestResult: Hashable {
    /// The colour decision for a result, independent of the UI framework that draws it.
    ///
    /// `timeout` and `bad` are rendered with the same existing error colour; they stay distinct
    /// because a timeout is not a measured slow latency and a surface may want to say so.
    public enum Tone: Hashable {
        case untested
        case timeout
        case good
        case medium
        case bad
    }

    /// The measured delay in milliseconds; `0` on a failed probe.
    public let delay: UInt16

    /// When the probe completed; the epoch means the node was never probed.
    public let completedAt: Date

    public init(delay: UInt16, completedAt: Date) {
        self.delay = delay
        self.completedAt = completedAt
    }

    /// Whether a completed probe result exists.
    ///
    /// The pair is written together, so a non-positive time is the "not tested" evidence the wire
    /// carries - EXCEPT that a positive delay is itself proof of a measurement. A producer that
    /// reports a delay without a time (an older kernel, a hand-built fixture) must still show that
    /// delay: turning it into "never tested" would hide a measurement the user already paid for, and
    /// the other clients (Dashboard, Desktop) render the same two fields as a success.
    public var hasResult: Bool {
        delay > 0 || completedAt.timeIntervalSince1970 > 0
    }

    /// Whether the last completed probe genuinely failed.
    public var isTimeout: Bool {
        hasResult && delay == 0
    }

    /// `123ms` for a success, the localized "Timeout" for a failure, and `nil` when never tested.
    ///
    /// `NSLocalizedString` rather than `String(localized:)` on purpose: this file imports
    /// Foundation only so the derivation can be compiled and tested without the app, and the test
    /// package has no `String(localized:)` initialiser.
    public var localizedResultText: String? {
        guard hasResult else { return nil }
        return isTimeout ? NSLocalizedString("Timeout", comment: "") : "\(delay)ms"
    }

    /// Which palette entry every surface should use for this result.
    public var tone: Tone {
        guard hasResult else { return .untested }
        guard delay > 0 else { return .timeout }
        if delay < 800 {
            return .good
        } else if delay < 1500 {
            return .medium
        } else {
            return .bad
        }
    }
}
