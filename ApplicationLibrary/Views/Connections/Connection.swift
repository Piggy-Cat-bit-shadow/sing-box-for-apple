import Foundation
import Libbox
import Perception

@MainActor
@Perceptible
public final class Connection: Identifiable {
    public nonisolated let id: String
    private(set) var value: LibboxConnection?

    /// Display values supplied by the screenshot fixture. A real row has `value` and no fixture;
    /// the fixture exists because a Go-backed `LibboxConnection` cannot be constructed off-device.
    private struct Fixture: Sendable {
        let inbound: String
        let inboundType: String
        let ipVersion: Int32
        let network: String
        let source: String
        let destination: String
        let domain: String
        let displayDestination: String
        let protocolName: String
        let user: String
        let fromOutbound: String
        let createdAt: Date
        let closedAt: Date?
        let upload: Int64
        let download: Int64
        let uploadTotal: Int64
        let downloadTotal: Int64
        let rule: String
        let outbound: String
        let outboundType: String
        let chain: [String]
    }

    private let fixture: Fixture?

    init(id: String, value: LibboxConnection) {
        self.id = id
        self.value = value
        fixture = nil
    }

    init(
        id: String,
        inbound: String,
        inboundType: String,
        ipVersion: Int32,
        network: String,
        source: String,
        destination: String,
        domain: String,
        displayDestination: String,
        protocolName: String,
        user: String,
        fromOutbound: String,
        createdAt: Date,
        closedAt: Date?,
        upload: Int64,
        download: Int64,
        uploadTotal: Int64,
        downloadTotal: Int64,
        rule: String,
        outbound: String,
        outboundType: String,
        chain: [String]
    ) {
        self.id = id
        value = nil
        fixture = Fixture(
            inbound: inbound,
            inboundType: inboundType,
            ipVersion: ipVersion,
            network: network,
            source: source,
            destination: destination,
            domain: domain,
            displayDestination: displayDestination,
            protocolName: protocolName,
            user: user,
            fromOutbound: fromOutbound,
            createdAt: createdAt,
            closedAt: closedAt,
            upload: upload,
            download: download,
            uploadTotal: uploadTotal,
            downloadTotal: downloadTotal,
            rule: rule,
            outbound: outbound,
            outboundType: outboundType,
            chain: chain
        )
    }

    func update(_ value: LibboxConnection) {
        guard let previous = self.value else {
            self.value = value
            return
        }
        guard previous.closedAt == 0 else { return }
        if value.closedAt != 0 ||
            previous.uplink != value.uplink ||
            previous.downlink != value.downlink ||
            previous.uplinkTotal != value.uplinkTotal ||
            previous.downlinkTotal != value.downlinkTotal
        {
            self.value = value
        }
    }

    var inbound: String { fixture?.inbound ?? value?.inbound ?? "" }
    var inboundType: String { fixture?.inboundType ?? value?.inboundType ?? "" }
    var ipVersion: Int32 { fixture?.ipVersion ?? value?.ipVersion ?? 0 }
    var network: String { fixture?.network ?? value?.network ?? "" }
    var source: String { fixture?.source ?? value?.source ?? "" }
    var destination: String { fixture?.destination ?? value?.destination ?? "" }
    var domain: String { fixture?.domain ?? value?.domain ?? "" }
    var displayDestination: String { fixture?.displayDestination ?? value?.displayDestination() ?? "" }
    var protocolName: String { fixture?.protocolName ?? value?.protocol ?? "" }
    var user: String { fixture?.user ?? value?.user ?? "" }
    var fromOutbound: String { fixture?.fromOutbound ?? value?.fromOutbound ?? "" }
    var createdAt: Date { fixture?.createdAt ?? value?.createdDate ?? Date() }
    var closedAt: Date? { fixture?.closedAt ?? value?.closedDate }
    var upload: Int64 { fixture?.upload ?? value?.uplink ?? 0 }
    var download: Int64 { fixture?.download ?? value?.downlink ?? 0 }
    var uploadTotal: Int64 { fixture?.uploadTotal ?? value?.uplinkTotal ?? 0 }
    var downloadTotal: Int64 { fixture?.downloadTotal ?? value?.downlinkTotal ?? 0 }
    var rule: String { fixture?.rule ?? value?.rule ?? "" }
    var outbound: String { fixture?.outbound ?? value?.outbound ?? "" }
    var outboundType: String { fixture?.outboundType ?? value?.outboundType ?? "" }
    var chain: [String] { fixture?.chain ?? value?.chain()?.toArray() ?? [] }
}

extension LibboxConnection {
    var createdDate: Date {
        Date(timeIntervalSince1970: Double(createdAt) / 1000)
    }

    var closedDate: Date? {
        closedAt > 0 ? Date(timeIntervalSince1970: Double(closedAt) / 1000) : nil
    }
}

struct ConnectionSearchTerm {
    private let field: String?
    private let value: String

    init(_ term: String) {
        let parts = term.components(separatedBy: ":")
        if parts.count == 2 {
            field = parts[0]
            value = parts[1]
        } else {
            field = nil
            value = term
        }
    }

    func matches(_ connection: LibboxConnection) -> Bool {
        switch field {
        case "network":
            return connection.network == value
        case "inbound":
            return connection.inbound.contains(value)
        case "inbound.type":
            return connection.inboundType == value
        case "source":
            return connection.source.contains(value)
        case "destination":
            return connection.destination.contains(value)
        case nil:
            return connection.destination.contains(value) || connection.domain.contains(value)
        default:
            return false
        }
    }
}
