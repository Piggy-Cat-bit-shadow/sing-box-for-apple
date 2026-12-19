import Libbox
import Library
import Perception
import SwiftUI

@MainActor
@Perceptible
public class ConnectionDataModel {
    /// Rows, loading state and observation ownership live in the Foundation-only
    /// `ConnectionListState`, so the disconnect/recovery/generation rules are directly testable on
    /// the host. It is intentionally tracked (not `@PerceptionIgnored`): both computed properties
    /// below read it, which lets the views observe the state that actually changes.
    private var listState = ConnectionListState<Connection>()

    public var filteredConnections: [Connection] {
        listState.rows
    }

    public var isLoading: Bool {
        listState.isLoading
    }

    private let commandClient: Library.CommandClient
    @PerceptionIgnored private var connectionsByID: [String: Connection] = [:]

    init(commandClient: Library.CommandClient) {
        self.commandClient = commandClient
    }

    func observe() async {
        let token = listState.beginObservation()
        defer { listState.endObservation(token) }

        for await connections in Perceptions({ [commandClient] in commandClient.connections }) {
            guard !Task.isCancelled, listState.accepts(token) else { break }
            guard let connections else { continue }
            updateFilteredConnections(connections, token: token)
        }
    }

    func finishLoading() {
        listState.finishLoading()
    }

    /// The command client is gone (tunnel stopped or connection lost). Clear the snapshot and
    /// leave the loading state so the page does not show a permanent spinner or stale live rows.
    func markServiceDisconnected() {
        connectionsByID.removeAll()
        listState.markServiceDisconnected()
    }

    // Ported from `hako-ui`'s `ConnectionListViewModel`, where the integration left it behind.
    /// The manual's high-density cases, as display rows.
    func seedDataDensityFixture() {
        func make(_ id: String, domain: String, ipVersion: Int32, network: String, protocolName: String,
                  rule: String, outbound: String, chain: [String], up: Int64, down: Int64,
                  upTotal: Int64, downTotal: Int64, closed: Bool = false) -> Connection {
            Connection(
                id: id,
                inbound: "tun-in",
                inboundType: "tun",
                ipVersion: ipVersion,
                network: network,
                source: ipVersion == 6 ? "[fd00::1]:51234" : "192.168.1.24:51234",
                destination: domain,
                domain: domain,
                displayDestination: domain,
                protocolName: protocolName,
                user: "",
                fromOutbound: outbound,
                createdAt: Date().addingTimeInterval(-120),
                closedAt: closed ? Date() : nil,
                upload: up,
                download: down,
                uploadTotal: upTotal,
                downloadTotal: downTotal,
                rule: rule,
                outbound: outbound,
                outboundType: "shadowsocks",
                chain: chain
            )
        }

        let rows: [Connection] = [
            make("d1",
                 domain: "very-long-subdomain-name.analytics.example-corporation-internal.example.com",
                 ipVersion: 4, network: "tcp", protocolName: "shadowsocks-2022-blake3-aes-256-gcm",
                 rule: "DOMAIN-SUFFIX,example.com", outbound: "Proxy Group With A Long Name",
                 chain: ["direct", "proxy-a", "proxy-b", "Proxy Group With A Long Name"],
                 up: 12_345_678, down: 9_876_543_210, upTotal: 1_234_567_890, downTotal: 12_345_678_901),
            make("d2", domain: "[2001:db8:85a3::8a2e:370:7334]:443",
                 ipVersion: 6, network: "tcp", protocolName: "",
                 rule: "IP-CIDR6,2001:db8::/32", outbound: "direct", chain: ["direct"],
                 up: 0, down: 512, upTotal: 0, downTotal: 512),
            make("d3", domain: "assets.测试站点.中国",
                 ipVersion: 4, network: "udp", protocolName: "",
                 rule: "域名后缀:中国", outbound: "direct", chain: ["direct"],
                 up: 0, down: 0, upTotal: 0, downTotal: 0),
            make("d4", domain: "cdn.example.net",
                 ipVersion: 4, network: "tcp", protocolName: "http",
                 rule: "GEOIP,CN", outbound: "proxy-a", chain: ["proxy-a", "proxy-b"],
                 up: 1_024, down: 1_048_576, upTotal: 98_304, downTotal: 734_003_200, closed: true),
        ]
        listState.replaceRows(rows)
        listState.finishLoading()
    }

    private func updateFilteredConnections(_ connections: [Libbox.Connection], token: UInt64) {
        var rows: [Connection] = []
        rows.reserveCapacity(connections.count)
        for value in connections {
            if let row = connectionsByID[value.id] {
                row.update(value)
                rows.append(row)
            } else {
                rows.append(Connection(value))
            }
        }
        let sameRows = rows.elementsEqual(listState.rows, by: { $0 === $1 })
        guard listState.receive(rows, token: token, isSameRows: { $0.elementsEqual($1, by: { $0 === $1 }) }) else { return }
        if !sameRows {
            connectionsByID = Dictionary(uniqueKeysWithValues: rows.lazy.map { ($0.id, $0) })
        }
    }
}

@MainActor
@Perceptible
public class ConnectionListViewModel: BaseViewModel {
    public var searchText = "" {
        didSet {
            guard commandClient.connectionSearch != searchText else { return }
            commandClient.connectionSearch = searchText
            commandClient.filterConnectionsNow()
        }
    }

    public var isSearching = false

    public var connectionStateFilter: ConnectionStateFilter {
        get { commandClient.connectionStateFilter }
        set {
            guard commandClient.connectionStateFilter != newValue else { return }
            commandClient.connectionStateFilter = newValue
            commandClient.filterConnectionsNow()
            saveStateFilterTask?.cancel()
            saveStateFilterTask = Task {
                await SharedPreferences.connectionStateFilter.set(newValue.rawValue)
            }
        }
    }

    public var connectionSort: ConnectionSort {
        get { commandClient.connectionSort }
        set {
            guard commandClient.connectionSort != newValue else { return }
            commandClient.connectionSort = newValue
            commandClient.filterConnectionsNow()
            saveSortTask?.cancel()
            saveSortTask = Task {
                await SharedPreferences.connectionSort.set(newValue.rawValue)
            }
        }
    }

    public let commandClient = Library.CommandClient([.connections])
    public let dataModel: ConnectionDataModel

    @PerceptionIgnored private var saveStateFilterTask: Task<Void, Never>?
    @PerceptionIgnored private var saveSortTask: Task<Void, Never>?

    override public init() {
        dataModel = ConnectionDataModel(commandClient: commandClient)
        super.init()
    }

    public func toggleSearch() {
        isSearching.toggle()
        if !isSearching {
            searchText = ""
        }
    }

    public func connect() {
        commandClient.connect()
        if Variant.screenshotMode {
            // `activity` asks for the high-density rows; every other state, and every case that
            // names none, keeps the empty page it had.
            if Variant.uiTestFixtureState == "activity" {
                dataModel.seedDataDensityFixture()
            } else {
                dataModel.finishLoading()
            }
        }
    }

    public func disconnect() {
        commandClient.disconnect()
        saveStateFilterTask = nil
        saveSortTask = nil
    }

    public func closeAllConnections() {
        // # Why this is not called inline
        //
        // The class is `@MainActor`, and `closeConnections()` is a synchronous gRPC call, so calling
        // it from here ran it on the main thread: an unresponsive command socket froze the
        // connection list, including the button that had just been pressed, until the call returned.
        // The call needs no view state, so it runs on its own executor and only the error comes back.
        Task { @MainActor [weak self] in
            do {
                try await Task.detached(priority: .userInitiated) {
                    try CommandTarget.standaloneClient().closeConnections()
                }.value
            } catch {
                self?.alert = AlertState(action: "close all connections", error: error)
            }
        }
    }
}
