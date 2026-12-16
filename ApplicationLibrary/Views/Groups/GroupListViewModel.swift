import Library
import Perception
import SwiftUI

@MainActor
@Perceptible
public class GroupListViewModel: BaseViewModel {
    public var groups: [OutboundGroup] = []
    public var testingGroups: Set<String> = []
    /// The members whose latency is being measured right now.
    ///
    /// A group test measures every member, so the members carry the state as well as the group:
    /// without it a sweep over a hundred and thirty-seven nodes shows one spinner on the header and
    /// nothing on the rows it is actually working through. `HakoGroupListView` reads this to put the
    /// spinner on the row, which is why the set exists here rather than in the page.
    public var testingItems: Set<String> = []

    @PerceptionIgnored private var pendingExpands: [String: Bool] = [:]
    /// The last selection the daemon or a read-back actually confirmed, per group. An optimistic
    /// tap overlays the row, but a rejected or failed attempt must restore this confirmed value,
    /// not an earlier optimistic tap.
    @PerceptionIgnored private var confirmedSelections: [String: String] = [:]
    /// In-flight latency tests per group/member. Heat-map rows can overlap a group sweep and
    /// individual tests can overlap each other, so a plain Set removed the spinner when the first
    /// of two overlapping tests finished.
    @PerceptionIgnored private var testingGroupCounts: [String: Int] = [:]
    @PerceptionIgnored private var testingItemCounts: [String: Int] = [:]
    /// The latest selection attempt per group.
    ///
    /// A group tag could not tell two attempts apart: `pendingSelections[groupTag]` was overwritten
    /// by the next tap and then settled whichever answer arrived last. The kernel now echoes the
    /// request id and the group revision of every selection, so the ledger can decide - for each
    /// answer - whether it still owns the row.
    @PerceptionIgnored private var selectionLedger = SelectionLedger()
    /// The in-flight task per group, so a newer tap cancels the older one instead of racing it.
    @PerceptionIgnored private var selectionTasks: [String: Task<Void, Never>] = [:]

    override public init() {
        super.init()
        isLoading = true
    }

    public func connect() {
        if Variant.screenshotMode {
            // The fixture's groups, from the one place that defines them. They used to be written
            // out here, and only here - so this sheet had two groups while Home, reading
            // `CommandClient.groups`, had none, and the two views disagreed about one number under
            // the very fixture that exists to make them comparable.
            groups = ScreenshotFixtureGroups.make()
            isLoading = false
        }
    }

    public func setGroups(_ newGroups: [OutboundGroup]?) {
        guard var newGroups else { return }
        for index in newGroups.indices {
            let tag = newGroups[index].tag
            confirmedSelections[tag] = newGroups[index].selected
            if let pending = selectionLedger.pendingSelection(for: tag) {
                if newGroups[index].selected == pending.outboundTag {
                    _ = selectionLedger.confirmFromStream(groupTag: tag, selectedTag: pending.outboundTag)
                } else {
                    // The read-back has not arrived yet. Keep the user's choice on screen, but
                    // only while an attempt is actually in flight: a failure clears the ledger
                    // entry, so a failed selection cannot pin this row forever.
                    newGroups[index].selected = pending.outboundTag
                }
            }
            if let pendingExpand = pendingExpands[tag] {
                if newGroups[index].isExpand == pendingExpand {
                    pendingExpands.removeValue(forKey: tag)
                } else {
                    newGroups[index].isExpand = pendingExpand
                }
            }
        }
        if newGroups != groups {
            groups = newGroups
        }
        isLoading = false
    }

    public func selectOutbound(groupTag: String, outboundTag: String) {
        if let index = groups.firstIndex(where: { $0.tag == groupTag }) {
            groups[index].selected = outboundTag
        }
        let request = selectionLedger.begin(groupTag: groupTag, outboundTag: outboundTag)
        // The newest attempt owns the row. Cancelling the older task is not what makes that true -
        // the ledger's request id is - but it stops an abandoned call from being driven further.
        selectionTasks[groupTag]?.cancel()
        selectionTasks[groupTag] = Task { [weak self] in
            await self?.doSelectOutbound(request)
        }
    }

    /// Sends the selection with its request identity and read-back expectations.
    ///
    /// `expectedRevision` is the last revision this client applied for the group, so the kernel can
    /// say `stale` when the group moved before the request arrived. The answer is applied only if
    /// `selectionLedger` still considers this attempt the latest one.
    private nonisolated func doSelectOutbound(_ request: SelectionRequest) async {
        do {
            let client = try CommandTarget.standaloneClient()
            let report = try client.selectOutboundWithRequest(
                request.groupTag,
                request.outboundTag,
                // The bridge binds the wire's uint64 as a signed 64-bit value; the ledger's
                // counters are small and non-negative, so the conversion cannot lose an identity.
                Int64(request.requestID),
                Int64(request.expectedRevision)
            )
            guard let readBack = SelectionReadBack.decode(report) else {
                await MainActor.run {
                    settleSelectionFailure(request, message: "the selection answer could not be read")
                }
                return
            }
            await MainActor.run {
                settleSelection(readBack, for: request)
            }
        } catch {
            await MainActor.run {
                settleSelectionFailure(request, message: error.localizedDescription)
            }
        }
    }

    private func settleSelection(_ readBack: SelectionReadBack, for request: SelectionRequest) {
        selectionTasks[request.groupTag] = nil
        switch selectionLedger.settle(readBack, for: request) {
        case let .applied(outboundTag, _, _):
            // The row shows what the group HOLDS, not what was requested: the daemon may have
            // applied a different member (a hard switch, or a group that refused the member).
            confirmedSelections[request.groupTag] = outboundTag
            if let index = groups.firstIndex(where: { $0.tag == request.groupTag }) {
                groups[index].selected = outboundTag
            }
        case .ignoredOlderRequest:
            // A newer tap already owns this group. Applying this answer is exactly the defect
            // the request identity exists to remove.
            break
        case .ignoredOlderRevision:
            restoreConfirmedSelection(for: request.groupTag)
        case let .unconfirmed(reason):
            restoreConfirmedSelection(for: request.groupTag)
            alert = AlertState(action: "select outbound", error: SelectionOrderingFailure(reason))
        case let .failed(reason):
            restoreConfirmedSelection(for: request.groupTag)
            alert = AlertState(action: "select outbound", error: SelectionOrderingFailure(reason))
        }
    }

    private func settleSelectionFailure(_ request: SelectionRequest, message: String) {
        selectionTasks[request.groupTag] = nil
        switch selectionLedger.fail(request, reason: message) {
        case let .failed(reason):
            restoreConfirmedSelection(for: request.groupTag)
            alert = AlertState(action: "select outbound", error: SelectionOrderingFailure(reason))
        case .applied, .ignoredOlderRequest, .ignoredOlderRevision, .unconfirmed:
            break
        }
    }

    private func restoreConfirmedSelection(for groupTag: String) {
        // A mismatched read-back leaves the ledger's attempt pending on purpose; keep the
        // optimistic row until that attempt is actually answered or fails.
        guard selectionLedger.pendingSelection(for: groupTag) == nil else { return }
        guard let confirmed = confirmedSelections[groupTag] else { return }
        if let index = groups.firstIndex(where: { $0.tag == groupTag }) {
            groups[index].selected = confirmed
        }
    }

    public func toggleExpand(groupTag: String) {
        guard let index = groups.firstIndex(where: { $0.tag == groupTag }) else { return }
        let previous = groups[index].isExpand
        withAnimation(.easeInOut(duration: 0.25)) {
            groups[index].isExpand.toggle()
        }
        let isExpand = groups[index].isExpand
        pendingExpands[groupTag] = isExpand
        Task {
            await setGroupExpand(tag: groupTag, isExpand: isExpand, previous: previous)
        }
    }

    private nonisolated func setGroupExpand(tag: String, isExpand: Bool, previous: Bool) async {
        do {
            try CommandTarget.standaloneClient().setGroupExpand(tag, isExpand)
        } catch {
            await MainActor.run {
                if pendingExpands[tag] == isExpand {
                    pendingExpands.removeValue(forKey: tag)
                    if let index = groups.firstIndex(where: { $0.tag == tag }) {
                        groups[index].isExpand = previous
                    }
                }
                alert = AlertState(action: "update group expansion", error: error)
            }
        }
    }

    /// The command client is gone (tunnel stopped or connection lost). Drop the live snapshot
    /// and in-flight state so the page and Home's shortcut do not keep showing dead data.
    public func markServiceDisconnected() {
        groups = []
        testingGroups.removeAll()
        testingItems.removeAll()
        testingGroupCounts.removeAll()
        testingItemCounts.removeAll()
        pendingExpands.removeAll()
        confirmedSelections.removeAll()
        for task in selectionTasks.values {
            task.cancel()
        }
        selectionTasks.removeAll()
        selectionLedger.resetForNewConnection()
        isLoading = false
    }

    public func performGroupURLTest(_ groupTag: String) {
        testingGroupCounts[groupTag, default: 0] += 1
        testingGroups.insert(groupTag)
        // A group test measures every member, so the members are marked as well: the header alone
        // cannot show which of a hundred and thirty-seven rows is being worked through. The set is
        // captured before the task starts so the same members are cleared even if the group's list
        // changes while the sweep is running.
        let members = groups.first { $0.tag == groupTag }?.items.map(\.tag) ?? []
        for member in members {
            testingItemCounts[member, default: 0] += 1
            testingItems.insert(member)
        }
        Task {
            await doURLTest(tag: groupTag)
            let groupRemaining = (testingGroupCounts[groupTag] ?? 0) - 1
            if groupRemaining <= 0 {
                testingGroupCounts.removeValue(forKey: groupTag)
                testingGroups.remove(groupTag)
            } else {
                testingGroupCounts[groupTag] = groupRemaining
            }
            for member in members {
                let remaining = (testingItemCounts[member] ?? 0) - 1
                if remaining <= 0 {
                    testingItemCounts.removeValue(forKey: member)
                    testingItems.remove(member)
                } else {
                    testingItemCounts[member] = remaining
                }
            }
        }
    }

    public func performURLTest(_ tag: String) {
        testingItemCounts[tag, default: 0] += 1
        testingItems.insert(tag)
        Task {
            await doURLTest(tag: tag)
            let remaining = (testingItemCounts[tag] ?? 0) - 1
            if remaining <= 0 {
                testingItemCounts.removeValue(forKey: tag)
                testingItems.remove(tag)
            } else {
                testingItemCounts[tag] = remaining
            }
        }
    }

    private nonisolated func doURLTest(tag: String) async {
        do {
            try CommandTarget.standaloneClient().urlTest(tag)
        } catch {
            await MainActor.run {
                alert = AlertState(action: "run URL test", error: error)
            }
        }
    }
}
