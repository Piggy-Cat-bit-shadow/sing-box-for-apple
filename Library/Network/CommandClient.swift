import Combine
import Foundation
import Libbox
import os
import Perception
#if canImport(UIKit)
    import UIKit
#endif

private let logger = Logger(category: "CommandClient")

public enum LogLevel: Int, CaseIterable, Identifiable {
    public var id: Self {
        self
    }

    case error = 2
    case warn = 3
    case info = 4
    case debug = 5
    case trace = 6

    public var name: String {
        switch self {
        case .error:
            return "Error"
        case .warn:
            return "Warn"
        case .info:
            return "Info"
        case .debug:
            return "Debug"
        case .trace:
            return "Trace"
        }
    }
}

public struct TrafficSnapshot {
    public var status: StatusMessage?
    public var uplinkHistory: [CGFloat]
    public var downlinkHistory: [CGFloat]

    public init(
        status: StatusMessage? = nil,
        uplinkHistory: [CGFloat] = Array(repeating: 0, count: 30),
        downlinkHistory: [CGFloat] = Array(repeating: 0, count: 30)
    ) {
        self.status = status
        self.uplinkHistory = uplinkHistory
        self.downlinkHistory = downlinkHistory
    }
}

@Perceptible
public class CommandClient {
    public enum ConnectionType {
        case status
        case groups
        case log
        case clashMode
        case connections
        case outbounds
    }

    public enum Event {
        case connected
        case error(String)
    }

    private let connectionTypes: [ConnectionType]
    private let localOnly: Bool
    @PerceptionIgnored private var commandClient: Libbox.CommandClient?
    @PerceptionIgnored private var connectTask: Task<Void, Never>?
    @PerceptionIgnored private var activeConnectionToken: UInt64 = 0
    /// The generation that owns the published `connections` snapshot. It advances whenever the
    /// service or the attempt changes, including a live subscription that ended without a new
    /// attempt being allowed. Late `updateConnections` queries and old client callbacks compare
    /// this value so they cannot publish across a disconnect.
    @PerceptionIgnored private var connectionListGeneration: UInt64 = 0
    @PerceptionIgnored private var isConnecting = false
    /// The interval carried by the current (or most recent) attempt. Demand changes rebuild only
    /// a live or connecting subscription; they never retry an attempt that already failed.
    @PerceptionIgnored private var activeStatusInterval: Int64?
    /// The subscription's lifecycle: whether one is wanted, whether it is parked for the
    /// background, whether live traffic selects the fast cadence, and whether a loss has already
    /// been recovered from.
    ///
    /// All of these decisions live in `CommandSubscriptionRecovery`, which is Foundation-only on
    /// purpose so that the tests compile the file that ships rather than a re-implementation of it.
    @PerceptionIgnored private var recovery = CommandSubscriptionRecovery()
    @PerceptionIgnored private var cancellables = Set<AnyCancellable>()
    public var isConnected: Bool
    public private(set) var isReconnecting = false
    public private(set) var startedAt: Date?
    public var lastError: String?
    public let events = PassthroughSubject<Event, Never>()
    // Coalesce traffic updates so SwiftUI re-renders once per status tick.
    private var trafficSnapshot = TrafficSnapshot()
    public var status: StatusMessage? {
        trafficSnapshot.status
    }

    public var statusPublisher: AnyPublisher<StatusMessage?, Never> {
        statusSubject.eraseToAnyPublisher()
    }

    private let statusSubject = CurrentValueSubject<StatusMessage?, Never>(nil)

    public var groups: [OutboundGroup]?
    public var outbounds: [Libbox.OutboundGroupItem]?
    /// The log window, as its own observable object.
    ///
    /// It is deliberately *not* a `@Published` property of this client. Every view reading the
    /// client through `@EnvironmentObject` is invalidated by any of its published properties
    /// changing, and the log window changes on a hundred-millisecond batch window - so it used to
    /// invalidate the dashboard's cards, and the two `Canvas` charts among them, at up to ten
    /// hertz for log lines none of them display. `LogStore` is the boundary: only the Logs page
    /// observes it. See `LogStore` and `LogHistory`.
    public let logStore: LogStore
    public var selectedLogLevel: Int?
    public var clashModeList: [String]
    public var clashMode: String

    public var connectionStateFilter = ConnectionStateFilter.active
    public var connectionSort = ConnectionSort.byDate
    public var connectionSearch = ""
    public var connections: [Libbox.Connection]?
    @PerceptionIgnored private lazy var connectionQueue = DispatchQueue(label: "CommandClient.connections", qos: .userInitiated)
    @PerceptionIgnored private var connectionsStore: Connections?

    public var uplinkHistory: [CGFloat] {
        trafficSnapshot.uplinkHistory
    }

    public var downlinkHistory: [CGFloat] {
        trafficSnapshot.downlinkHistory
    }

    public init(_ connectionTypes: [ConnectionType], logMaxLines: Int = 3000, localOnly: Bool = false) {
        self.connectionTypes = connectionTypes
        self.localOnly = localOnly
        logStore = LogStore(maxLines: logMaxLines)
        clashModeList = []
        clashMode = ""
        isConnected = false
        #if canImport(UIKit)
            NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
                .sink { [weak self] _ in
                    self?.suspend()
                }
                .store(in: &cancellables)
            NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
                .sink { [weak self] _ in
                    self?.resume()
                }
                .store(in: &cancellables)
        #endif
    }

    public convenience init(_ connectionType: ConnectionType, logMaxLines: Int = 300, localOnly: Bool = false) {
        self.init([connectionType], logMaxLines: logMaxLines, localOnly: localOnly)
    }

    deinit {
        connectTask?.cancel()
        try? commandClient?.disconnect()
    }

    public func setupMockData() {
        isConnected = true
        // The three modes are Clash's, and sing-box has no built-in outbound mode - the core
        // derives the list from `clash_mode` actions in the reader's own rules, so a normal
        // configuration has none. They are installed only when the fixture is not being asked for
        // a configuration without them: `test14bOutboundModeWhenTheConfigurationDefinesIt` needs
        // them present and `test14OutboundModeIsAbsentByDefault` needs them absent, from the same
        // launch. Absent means an empty list rather than a sentinel, which is what a real
        // configuration with no `clash_mode` action reports.
        if Variant.uiTestFixtureState != "noClashModes" {
            clashModeList = ["rule", "global", "direct"]
            clashMode = "rule"
        }
        trafficSnapshot = TrafficSnapshot(
            uplinkHistory: Array(repeating: CGFloat(1000), count: 30),
            downlinkHistory: Array(repeating: CGFloat(5000), count: 30)
        )
        // The groups the fixture shows, published here so that every view counting them counts the
        // same ones. Home reads this property; the proxy sheet seeds its own view model from the
        // same call. Before this, only the sheet had them, so under the fixture it reported two
        // groups while Home - reading a property nothing ever wrote - reported none.
        groups = ScreenshotFixtureGroups.make()
    }

    public func connect() {
        guard !isConnected, !isConnecting else {
            return
        }
        // Record intent even while parked: the foreground resume opens this connection later.
        // An explicit disconnect clears wanted and parked state, so resume cannot revive it.
        recovery.connectionRequested()
        guard !recovery.isSuspended else {
            return
        }
        startConnection()
    }

    /// A live traffic card holds this lease while mounted. Acquiring demand never starts a
    /// connection by itself; it only changes the cadence of one that is already wanted.
    @discardableResult
    public func acquireLiveTrafficLease() -> CommandLiveTrafficLease {
        let lease = recovery.acquireLiveTrafficLease()
        reconcileStatusInterval()
        return lease
    }

    @discardableResult
    public func releaseLiveTrafficLease(_ lease: CommandLiveTrafficLease) -> Bool {
        guard recovery.releaseLiveTrafficLease(lease) else {
            return false
        }
        reconcileStatusInterval()
        return true
    }

    private func startConnection() {
        if let connectTask {
            connectTask.cancel()
            self.connectTask = nil
        }
        if let commandClient {
            try? commandClient.disconnect()
            self.commandClient = nil
        }
        recovery.connectionRequested()
        let statusInterval = recovery.statusIntervalNanoseconds
            ?? CommandSubscriptionCadence.ordinaryIntervalNanoseconds
        activeStatusInterval = statusInterval
        isConnecting = true
        resetConnectionsForNewAttempt()
        activeConnectionToken &+= 1
        let token = activeConnectionToken
        let listToken = connectionListGeneration
        connectTask = Task { [weak self] in
            await self?.performConnection(token: token, listToken: listToken, statusInterval: statusInterval)
        }
    }

    public func disconnect() {
        // A teardown this object asked for: no loss to recover from, and the next explicit
        // `connect()` starts from a clean slate.
        recovery.teardownRequested()
        isReconnecting = false
        closeConnection()
        if isConnected {
            isConnected = false
        }
        startedAt = nil
    }

    /// Re-establish the subscription after a connection that was live ended on its own.
    ///
    /// This is the one case the foreground ensure cannot see. `scenePhase` becoming active calls
    /// `ExtensionEnvironments.connect()`, which only connects when `!isConnected` - and at that
    /// instant the loss has usually not been observed yet, so `isConnected` is still `true` and
    /// that call returns without doing anything. The observation then arrives here, a moment
    /// later, and nothing else is watching for it: without this, the status stream stays dead and
    /// every card that reads `status` stops updating until the app is relaunched.
    ///
    /// The decision itself - whether a subscription is still wanted, whether the connection is
    /// parked, and whether this loss has already been recovered from - is
    /// `CommandSubscriptionRecovery.recoverIfNeeded(wasLive:)`, which is where the bound to one
    /// attempt per loss lives.
    ///
    /// `recoverIfNeeded` is the single admission check for this loss; once it says yes the new
    /// attempt is started directly. Going through `connect()` here lost the retry when the
    /// connection reported Connected and Disconnected before `finishConnectionAttempt` had cleared
    /// `isConnecting`: the "already connecting" refusal then consumed the one allowed recovery and
    /// nothing retried. `startConnection()` bumps the generation token so the previous stream and
    /// its late completion can no longer publish, and cancels the superseded connect task.
    private func recoverFromUnexpectedLoss(wasLive: Bool) {
        guard recovery.recoverIfNeeded(wasLive: wasLive) else {
            return
        }
        startConnection()
    }

    private func closeConnection() {
        if let connectTask {
            connectTask.cancel()
            self.connectTask = nil
        }
        isConnecting = false
        activeStatusInterval = nil
        activeConnectionToken &+= 1
        discardConnectionsForDisconnectedService()
        if let commandClient {
            try? commandClient.disconnect()
            self.commandClient = nil
        }
    }

    /// A failed attempt or a lost subscription publishes an authoritative empty list. This both
    /// clears rows from the dead service and ends the initial loading state of a page whose
    /// attempt never produced a baseline.
    private func discardConnectionsForDisconnectedService() {
        connectionListGeneration &+= 1
        connectionsStore = nil
        if connections?.isEmpty != true {
            connections = []
        }
    }

    /// A new attempt fences the previous service's list work and clears rows that belonged to it.
    /// `nil` is kept for a first-ever attempt: the official page's Loading... state lasts until a
    /// snapshot or a failed attempt, while the Hako page keeps its separate isConnected handling.
    private func resetConnectionsForNewAttempt() {
        connectionListGeneration &+= 1
        connectionsStore = nil
        if let existing = connections, !existing.isEmpty {
            connections = []
        }
    }

    private func suspend() {
        guard !recovery.isSuspended else {
            return
        }
        if recovery.wantsConnection, isConnected || isConnecting {
            closeConnection()
        }
        recovery.suspend()
    }

    private func resume() {
        guard recovery.isSuspended else {
            return
        }
        recovery.resume()
        guard recovery.wantsConnection else {
            return
        }
        isReconnecting = true
        startConnection()
    }

    /// Re-subscribe through the existing token-fenced path when visibility changes the selected
    /// interval. Only an active subscription is replaced; no second connection is ever opened.
    private func reconcileStatusInterval() {
        guard recovery.wantsConnection, !recovery.isSuspended,
              isConnected || isConnecting,
              let statusInterval = recovery.statusIntervalNanoseconds,
              statusInterval != activeStatusInterval else {
            return
        }
        startConnection()
    }

    public func loadStartedAt() {
        guard isConnected, startedAt == nil else { return }
        let token = activeConnectionToken
        Task.detached { [weak self] in
            guard let client = try? CommandTarget.standaloneClient(),
                  let value = try? client.getStartedAt(),
                  value > 0
            else { return }
            let date = Date(timeIntervalSince1970: Double(value) / 1000)
            await MainActor.run {
                guard let self, self.activeConnectionToken == token, self.isConnected else { return }
                self.startedAt = date
            }
        }
    }

    /// Empties the log window at the reader's or the core's request.
    ///
    /// Kept on the client because the core asks for it here, but the state itself belongs to
    /// `logStore` - this client no longer publishes log lines.
    public func clearLogs() {
        logStore.clear()
    }

    public func filterConnectionsNow() {
        guard let store = connectionsStore else { return }
        updateConnections(store, events: nil)
    }

    private func updateConnections(_ store: Connections, events: ConnectionEvents?) {
        let token = activeConnectionToken
        let listToken = connectionListGeneration
        let state = connectionStateFilter
        let sort = connectionSort
        let search = connectionSearch
        connectionQueue.async {
            if let events {
                store.applyEvents(events)
            }
            let snapshot = store.query(Int32(state.rawValue), Int32(sort.rawValue), search, 0).items
            DispatchQueue.main.async { [weak self] in
                guard let self, self.activeConnectionToken == token,
                      self.connectionListGeneration == listToken,
                      self.connectionStateFilter == state, self.connectionSort == sort,
                      self.connectionSearch == search else { return }
                self.connections = snapshot
            }
        }
    }

    private func initializeConnectionFilterState() async {
        let newFilter: ConnectionStateFilter = await .init(rawValue: SharedPreferences.connectionStateFilter.get()) ?? .active
        let newSort: ConnectionSort = await .init(rawValue: SharedPreferences.connectionSort.get()) ?? .byDate
        await MainActor.run {
            connectionStateFilter = newFilter
            connectionSort = newSort
        }
    }

    private nonisolated func performConnection(token: UInt64, listToken: UInt64, statusInterval: Int64) async {
        if connectionTypes.contains(.connections) {
            await initializeConnectionFilterState()
        }

        let commands: [Int32] = connectionTypes.map { connectionType in
            switch connectionType {
            case .status:
                CommandStatus
            case .groups:
                CommandGroup
            case .log:
                CommandLog
            case .clashMode:
                CommandClashMode
            case .connections:
                CommandConnections
            case .outbounds:
                CommandOutbounds
            }
        }
        let clientOptions = CommandClientOptions(commands: commands, statusInterval: statusInterval)
        let client: Libbox.CommandClient
        if !localOnly, let server = CommandTarget.remoteServer {
            do {
                client = try newRemoteCommandClient(clientHandler(self, connectionToken: token, listToken: listToken), clientOptions, CommandTarget.libboxOptions(server))!
            } catch {
                await reportConnectError(token: token, error: error)
                await finishConnectionAttempt(token: token, client: nil)
                return
            }
        } else {
            client = newCommandClient(clientHandler(self, connectionToken: token, listToken: listToken), clientOptions)!
        }
        do {
            try client.connect()
        } catch {
            await reportConnectError(token: token, error: error)
            await finishConnectionAttempt(token: token, client: nil)
            return
        }
        await finishConnectionAttempt(token: token, client: client)
    }

    private func reportConnectError(token: UInt64, error: Error) async {
        await MainActor.run { [self] in
            guard token == activeConnectionToken else { return }
            if isConnected {
                isConnected = false
            }
            isReconnecting = false
            startedAt = nil
            discardConnectionsForDisconnectedService()
            events.send(.error(error.localizedDescription))
        }
    }

    private func finishConnectionAttempt(token: UInt64, client: Libbox.CommandClient?) async {
        await MainActor.run { [self] in
            guard token == activeConnectionToken else {
                if let client {
                    try? client.disconnect()
                }
                return
            }
            isConnecting = false
            connectTask = nil
            if let client {
                commandClient = client
            }
        }
    }

    private final class clientHandler: CommandClientHandler, @unchecked Sendable {
        private weak var commandClient: CommandClient?
        private let connectionToken: UInt64
        private let listToken: UInt64
        private var lastGroups: [OutboundGroup]?

        init(_ commandClient: CommandClient, connectionToken: UInt64, listToken: UInt64) {
            self.commandClient = commandClient
            self.connectionToken = connectionToken
            self.listToken = listToken
        }

        private func activeClient() -> CommandClient? {
            guard let commandClient,
                  commandClient.activeConnectionToken == connectionToken,
                  commandClient.connectionListGeneration == listToken else {
                return nil
            }
            return commandClient
        }

        func connected() {
            DispatchQueue.main.async { [self] in
                guard let commandClient = activeClient() else { return }
                if commandClient.connectionTypes.contains(.log) {
                    commandClient.logStore.resetForNewConnection()
                }
                commandClient.isConnected = true
                commandClient.isReconnecting = false
                // A connection that actually came up re-arms the recovery, so a later loss can be
                // recovered from in its turn. This is what keeps the bound to "one attempt per
                // loss" rather than "one attempt per process".
                commandClient.recovery.connectionEstablished()
                if commandClient.startedAt != nil {
                    commandClient.startedAt = nil
                    commandClient.loadStartedAt()
                }
                commandClient.events.send(.connected)
            }
        }

        func disconnected(_ message: String) {
            DispatchQueue.main.async { [self] in
                guard let commandClient = activeClient() else { return }
                if !message.isEmpty {
                    commandClient.lastError = message
                }
                // Whether this was a live subscription ending, as opposed to an attempt that never
                // established one. Only the former is a loss the user can see as "the cards
                // stopped"; the latter already reports through `lastError`.
                let wasLive = commandClient.isConnected
                commandClient.isConnected = false
                commandClient.isReconnecting = false
                commandClient.startedAt = nil
                commandClient.discardConnectionsForDisconnectedService()
                if !message.isEmpty {
                    commandClient.events.send(.error(message))
                }
                if wasLive {
                    commandClient.recoverFromUnexpectedLoss(wasLive: wasLive)
                }
            }
            if !message.isEmpty {
                logger.debug("client disconnected: \(message)")
            }
        }

        func setDefaultLogLevel(_ level: Int32) {
            DispatchQueue.main.async { [self] in
                guard let commandClient = activeClient() else { return }
                // Log state, so it is published by the store and not by the client: a level report
                // must not invalidate a view that only draws traffic.
                commandClient.logStore.setDefaultLogLevel(Int(level))
            }
        }

        func clearLogs() {
            DispatchQueue.main.async { [self] in
                guard let commandClient = activeClient() else { return }
                commandClient.clearLogs()
            }
        }

        func writeLogs(_ messageList: [Libbox.LogEntry]) {
            guard activeClient() != nil else { return }

            // Collect new logs
            let newLogs = messageList.map { LogEntry(level: Int($0.level), message: $0.message) }

            DispatchQueue.main.async { [self] in
                guard let commandClient = activeClient() else { return }
                // The store owns the window, the drop count, the loaded-backlog flag and the
                // announcement; this callback's job is only to hand it the batch from the connection
                // that is still current. An empty batch is still handed over: the core's first
                // message after a subscription is the backlog, and it can be empty, which is what
                // turns "still loading" into "no logs".
                commandClient.logStore.append(newLogs)
            }
        }

        func writeStatus(_ message: StatusMessage) {
            DispatchQueue.main.async { [self] in
                guard let commandClient = activeClient() else { return }
                var snapshot = commandClient.trafficSnapshot
                snapshot.status = message
                if message.trafficAvailable {
                    snapshot.uplinkHistory.removeFirst()
                    snapshot.uplinkHistory.append(CGFloat(message.uplink))

                    snapshot.downlinkHistory.removeFirst()
                    snapshot.downlinkHistory.append(CGFloat(message.downlink))
                }
                commandClient.trafficSnapshot = snapshot
                commandClient.statusSubject.send(message)
            }
        }

        func writeGroups(_ groups: [Libbox.OutboundGroup]) {
            guard activeClient() != nil else { return }
            let newGroups = groups.map(OutboundGroup.init)
            if newGroups == lastGroups {
                return
            }
            lastGroups = newGroups
            DispatchQueue.main.async { [self] in
                guard let commandClient = activeClient() else { return }
                commandClient.groups = newGroups
            }
        }

        func writeOutbounds(_ message: [Libbox.OutboundGroupItem]) {
            guard activeClient() != nil else { return }
            DispatchQueue.main.async { [self] in
                guard let commandClient = activeClient() else { return }
                commandClient.outbounds = message
            }
        }

        func initializeClashMode(_ modeList: [String], _ currentMode: String) {
            DispatchQueue.main.async { [self] in
                guard let commandClient = activeClient() else { return }
                commandClient.clashModeList = modeList
                commandClient.clashMode = currentMode
            }
        }

        func updateClashMode(_ newMode: String) {
            DispatchQueue.main.async { [self] in
                guard let commandClient = activeClient() else { return }
                commandClient.clashMode = newMode
            }
        }

        func writeConnectionEvents(_ events: ConnectionEvents?) {
            guard let events else {
                return
            }
            DispatchQueue.main.async { [self] in
                guard let commandClient = activeClient() else { return }
                let store: Connections
                if let existing = commandClient.connectionsStore {
                    store = existing
                } else {
                    store = newConnections()!
                    commandClient.connectionsStore = store
                }
                commandClient.updateConnections(store, events: events)
            }
        }
    }
}

public enum ConnectionStateFilter: Int, CaseIterable, Identifiable {
    public var id: Self {
        self
    }

    case all
    case active
    case closed
}

public extension ConnectionStateFilter {
    var name: String {
        switch self {
        case .all:
            return NSLocalizedString("All", comment: "")
        case .active:
            return NSLocalizedString("Active", comment: "")
        case .closed:
            return NSLocalizedString("Closed", comment: "")
        }
    }
}

public enum ConnectionSort: Int, CaseIterable, Identifiable {
    public var id: Self {
        self
    }

    case byDate
    case byTraffic
    case byTrafficTotal
}

public extension ConnectionSort {
    var name: String {
        switch self {
        case .byDate:
            return NSLocalizedString("Date", comment: "")
        case .byTraffic:
            return NSLocalizedString("Traffic", comment: "")
        case .byTrafficTotal:
            return NSLocalizedString("Traffic Total", comment: "")
        }
    }
}
