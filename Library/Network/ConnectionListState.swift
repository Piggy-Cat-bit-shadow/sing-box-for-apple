import Foundation

/// The presentation state of the connection list, shared by the Hako Activity page and the
/// official Connections page.
///
/// `ConnectionDataModel` used to keep the rows and the loading flag itself while reading only
/// `CommandClient.connections`. A service loss flipped `isConnected` but left that snapshot
/// untouched, so the official page kept its stale rows (or its initial spinner) until something
/// happened to replace the array. Only the Hako page separately watched `isConnected` and cleared
/// the model, which is why the same libbox state looked different on the two entry points.
///
/// The rules about which snapshot is current belong to the model, not to a view:
///
///   * `nil` is "no snapshot received for this attempt yet" - it neither clears rows nor ends
///     loading;
///   * a non-nil array is authoritative, including `[]` (a disconnected service or a real empty
///     list), so receiving it ends loading and replaces the rows;
///   * only the latest observation lease may publish. Starting a new `.task` or finishing an old
///     one retires every earlier lease, so a late completion from an old view cannot overwrite a
///     newer baseline;
///   * a service disconnect drops the rows immediately and ends loading, without retiring the
///     observer: the page stays alive and must accept the next baseline when the service returns.
///
/// Foundation only, so the tests in `Tests/HakoScreenState` compile the file that ships rather
/// than a second implementation of these decisions.
public struct ConnectionListState<Row> {
    /// The rows currently shown by the list.
    public private(set) var rows: [Row]

    /// Whether the list still has no authoritative result for the current observation.
    public private(set) var isLoading: Bool

    /// The lease handed to the observer that may publish next.
    private var observationToken: UInt64 = 0

    public init(rows: [Row] = [], isLoading: Bool = true) {
        self.rows = rows
        self.isLoading = isLoading
    }

    /// Starts a new observer and retires every earlier observation lease.
    ///
    /// The returned token must be passed to `receive` and to `endObservation`. Two simultaneous
    /// `.task` lifetimes cannot both publish: the newer `observe()` wins, and a completion that
    /// belongs to the previous view is ignored.
    public mutating func beginObservation() -> UInt64 {
        observationToken &+= 1
        return observationToken
    }

    /// Ends an observation lease. Ending a lease that has already been superseded is a no-op, so
    /// an old task finishing late cannot invalidate the new task's lease.
    public mutating func endObservation(_ token: UInt64) {
        guard token == observationToken else { return }
        observationToken &+= 1
    }

    /// Whether this observer is still the one allowed to publish.
    public func accepts(_ token: UInt64) -> Bool {
        token == observationToken
    }

    /// Applies a snapshot from the current observation.
    ///
    /// - Parameters:
    ///   - snapshot: `nil` means no snapshot has arrived yet; `[]` is an authoritative empty list.
    ///   - token: the lease returned by `beginObservation()`.
    ///   - isSameRows: keeps the existing array (and its object identity) when the incoming rows
    ///     are the same instances in the same order; the row objects update themselves in place.
    /// - Returns: whether the snapshot was accepted. A stale token never changes state.
    @discardableResult
    public mutating func receive(
        _ snapshot: [Row]?,
        token: UInt64,
        isSameRows: ([Row], [Row]) -> Bool
    ) -> Bool {
        guard accepts(token), let snapshot else { return false }
        isLoading = false
        if !isSameRows(rows, snapshot) {
            rows = snapshot
        }
        return true
    }

    /// Drops the service's rows and leaves the loading state. The observer lease is deliberately
    /// kept: the same page remains mounted and must accept the next baseline after reconnection.
    public mutating func markServiceDisconnected() {
        rows.removeAll()
        isLoading = false
    }

    /// Ends loading without replacing the rows (used by the screenshot fixture, and safe to call
    /// repeatedly).
    public mutating func finishLoading() {
        isLoading = false
    }

    /// Replaces the rows directly (used by the screenshot fixture only).
    public mutating func replaceRows(_ rows: [Row]) {
        self.rows = rows
    }
}
