import Foundation

/// Identity for one in-flight latency-test action.
///
/// `resetForNewConnection()` advances the tracker generation; a completion carrying an older
/// token is ignored, so a task that outlives a disconnect cannot remove the spinner of a newer
/// test started after reconnect.
public struct LatencyTestToken: Equatable, Sendable {
    public let generation: UInt64

    init(generation: UInt64) {
        self.generation = generation
    }
}

/// Reference-counted, connection-scoped bookkeeping for group/member latency tests.
public struct LatencyTestTracker: Equatable, Sendable {
    private var generation: UInt64 = 0
    private var groupCounts: [String: Int] = [:]
    private var itemCounts: [String: Int] = [:]

    public init() {}

    public var testingGroups: Set<String> {
        Set(groupCounts.keys)
    }

    public var testingItems: Set<String> {
        Set(itemCounts.keys)
    }

    public mutating func beginGroup(_ tag: String, members: [String]) -> LatencyTestToken {
        groupCounts[tag, default: 0] += 1
        for member in members {
            itemCounts[member, default: 0] += 1
        }
        return LatencyTestToken(generation: generation)
    }

    public mutating func endGroup(_ tag: String, members: [String], token: LatencyTestToken) {
        guard token.generation == generation else { return }
        decrement(&groupCounts, key: tag)
        for member in members {
            decrement(&itemCounts, key: member)
        }
    }

    public mutating func beginItem(_ tag: String) -> LatencyTestToken {
        itemCounts[tag, default: 0] += 1
        return LatencyTestToken(generation: generation)
    }

    public mutating func endItem(_ tag: String, token: LatencyTestToken) {
        guard token.generation == generation else { return }
        decrement(&itemCounts, key: tag)
    }

    public mutating func resetForNewConnection() {
        generation &+= 1
        groupCounts.removeAll()
        itemCounts.removeAll()
    }

    private func decrement(_ counts: inout [String: Int], key: String) {
        guard let current = counts[key] else { return }
        if current <= 1 {
            counts.removeValue(forKey: key)
        } else {
            counts[key] = current - 1
        }
    }
}

public struct GroupExpandPending: Equatable, Sendable {
    public let requestID: UInt64
    public let isExpand: Bool
}

/// Per-group expansion requests with operation identity.
///
/// A leaf bool is not enough for a fast expand/collapse/expand sequence: the first request's late
/// failure would otherwise look like the third request and clear/rollback the wrong operation.
public struct GroupExpandRequestTracker: Equatable, Sendable {
    private var pending: [String: GroupExpandPending] = [:]
    private var confirmed: [String: Bool] = [:]
    private var nextRequestID: UInt64 = 0

    public init() {}

    public func pendingRequest(for groupTag: String) -> GroupExpandPending? {
        pending[groupTag]
    }

    public mutating func begin(groupTag: String, isExpand: Bool) -> UInt64 {
        nextRequestID &+= 1
        pending[groupTag] = GroupExpandPending(requestID: nextRequestID, isExpand: isExpand)
        return nextRequestID
    }

    /// Applies a server snapshot. The snapshot updates the last confirmed value; a different
    /// pending operation stays overlaid on screen. Returns the value the row should show.
    public mutating func applyStream(groupTag: String, isExpand: Bool) -> Bool {
        confirmed[groupTag] = isExpand
        if let current = pending[groupTag], current.isExpand != isExpand {
            return current.isExpand
        }
        if pending[groupTag] != nil {
            pending.removeValue(forKey: groupTag)
        }
        return isExpand
    }

    /// The last value the daemon actually reported for this group.
    public func confirmedValue(for groupTag: String) -> Bool? {
        confirmed[groupTag]
    }

    /// Returns true only when `requestID` still owns this group; the caller may then roll back.
    public mutating func fail(requestID: UInt64, groupTag: String) -> Bool {
        guard let current = pending[groupTag], current.requestID == requestID else {
            return false
        }
        pending.removeValue(forKey: groupTag)
        return true
    }

    public mutating func clearForNewConnection() {
        pending.removeAll()
        confirmed.removeAll()
        // Keep nextRequestID monotonic so a cancelled request cannot be mistaken for a new one.
    }
}
