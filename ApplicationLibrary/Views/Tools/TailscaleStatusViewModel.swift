import Foundation
import Libbox
import Library
import Perception
import SwiftUI

public struct TailscalePeerData: Identifiable {
    public let id: String
    public let stableID: String
    public let hostName: String
    public let dnsName: String
    public let os: String
    public let tailscaleIPs: [String]
    public let sshHostKeys: [String]
    public let online: Bool
    public let exitNode: Bool
    public let exitNodeOption: Bool
    public let shareeNode: Bool
    public let expired: Bool
    public let active: Bool
    public let rxBytes: Int64
    public let txBytes: Int64
    public let keyExpiry: Int64
    public let lastSeen: Int64
    public let canReceiveFiles: Bool

    public var displayName: String {
        let segment = dnsName.split(separator: ".").first.map(String.init) ?? ""
        return segment.isEmpty ? hostName : segment
    }
}

public struct TailscaleUserGroupData: Identifiable {
    public let id: Int64
    public let loginName: String
    public let displayName: String
    public let profilePicURL: String
    public let peers: [TailscalePeerData]
}

public struct TailscaleEndpointData: Identifiable {
    public let id: String
    public let endpointTag: String
    public let backendState: String
    public let stateText: String
    public let authURL: String
    public let networkName: String
    public let magicDNSSuffix: String
    public let selfPeer: TailscalePeerData?
    public let exitNode: TailscalePeerData?
    public let userGroups: [TailscaleUserGroupData]
    public let keyAuth: Bool
    public let canShareFiles: Bool
    public let waitingFileCount: Int32
    public let receivingFileCount: Int32
    public let unreadFileCount: Int32

    public var pendingFileCount: Int {
        Int(waitingFileCount) + Int(receivingFileCount)
    }

    public var hasExitNodeCandidates: Bool {
        if exitNode != nil {
            return true
        }
        let selfStableID = selfPeer?.stableID
        return userGroups.contains { group in
            group.peers.contains { $0.exitNodeOption && $0.stableID != selfStableID }
        }
    }
}

@MainActor
@Perceptible
public final class TailscaleStatusViewModel: BaseViewModel {
    public var endpoints: [TailscaleEndpointData] = []
    public var isSubscribed = false

    @PerceptionIgnored public weak var peerStore: TailscaleSSHPeerStore?
    @PerceptionIgnored public weak var environments: ExtensionEnvironments?
    @PerceptionIgnored private var statusSubscription: TailscaleStatusSubscription?
    /// Who owns the subscription while the core is still answering with its handle.
    @PerceptionIgnored private var ownership = SubscriptionOwnership()

    public func subscribe() {
        guard !isSubscribed else { return }
        isSubscribed = true
        let token = ownership.begin()

        let handler = StatusHandler(self)
        Task { [weak self] in
            do {
                let subscription = try await Task.detached {
                    try CommandTarget.standaloneClient().subscribeTailscaleStatus(handler)
                }.value
                guard let self else {
                    // The page is gone; the handle was created for nobody.
                    try? subscription?.close()
                    return
                }
                guard self.ownership.isCurrent(token), self.isSubscribed else {
                    // `cancel()` ran while the core was producing this handle. Adopting it now would
                    // leave a live stream nothing can close, which is how every visit to the tools
                    // page used to leave one behind.
                    try? subscription?.close()
                    return
                }
                self.statusSubscription = subscription
            } catch {
                guard let self, self.ownership.isCurrent(token) else { return }
                self.isSubscribed = false
                self.endpoints = []
                // Same classification as the stream's own error path: a core that is not running
                // yet, or one that has no such subscription, is not a Tailscale fault and must not
                // become a modal.
                let failure = StatusSubscriptionFailure.classify(error.localizedDescription)
                failure.log("tailscale", message: error.localizedDescription)
            }
        }
    }

    deinit {
        try? statusSubscription?.close()
    }

    public func cancel() {
        ownership.invalidate()
        try? statusSubscription?.close()
        statusSubscription = nil
        isSubscribed = false
        endpoints = []
        peerStore?.sshPeers = []
        peerStore?.quickConnectPeerIDs = []
        setUnreadCount(0)
    }

    fileprivate func setUnreadCount(_ count: Int) {
        guard let environments, environments.taildropUnreadCount != count else { return }
        environments.taildropUnreadCount = count
    }

    public func endpoint(tag: String) -> TailscaleEndpointData? {
        endpoints.first { $0.endpointTag == tag }
    }

    public func setExitNode(endpointTag: String, stableID: String) async {
        do {
            try await Task.detached {
                try CommandTarget.standaloneClient().setTailscaleExitNode(endpointTag, stableID)
            }.value
        } catch {
            alert = AlertState(action: "set exit node", error: error)
        }
    }

    public func logout(endpointTag: String) async {
        do {
            try await Task.detached {
                try CommandTarget.standaloneClient().tailscaleLogout(endpointTag)
            }.value
        } catch {
            alert = AlertState(action: "logout", error: error)
        }
    }

    public func reauthenticate(endpointTag: String) async throws {
        try await Task.detached {
            try CommandTarget.standaloneClient().tailscaleReauthenticate(endpointTag)
        }.value
    }

    fileprivate func updateSSHPeersOnService(_ endpoints: [TailscaleEndpointData]) {
        var allSSHPeers: [TailscaleSSHPeerEntry] = []
        for endpoint in endpoints {
            for group in endpoint.userGroups {
                for peer in group.peers where peer.online && !peer.sshHostKeys.isEmpty && !peer.tailscaleIPs.isEmpty {
                    allSSHPeers.append(TailscaleSSHPeerEntry(
                        endpointTag: endpoint.endpointTag,
                        displayName: peer.displayName,
                        peerAddress: peer.tailscaleIPs.first!,
                        stableID: peer.stableID,
                        sshHostKeys: peer.sshHostKeys
                    ))
                }
            }
        }
        peerStore?.sshPeers = allSSHPeers
        Task {
            let qcSet = await SharedPreferences.tailscaleSSHQuickConnectPeers.get()
            peerStore?.quickConnectPeerIDs = qcSet
        }
    }

    private final class StatusHandler: TailscaleStatusHandler, @unchecked Sendable {
        private weak var viewModel: TailscaleStatusViewModel?

        init(_ viewModel: TailscaleStatusViewModel?) {
            self.viewModel = viewModel
        }

        func onStatusUpdate(_ status: TailscaleStatusUpdate) {
            let endpoints = Self.convertUpdate(status)
            DispatchQueue.main.async { [self] in
                guard let viewModel, viewModel.isSubscribed else { return }
                viewModel.endpoints = endpoints
                viewModel.updateSSHPeersOnService(endpoints)
                viewModel.setUnreadCount(endpoints.reduce(0) { $0 + Int($1.unreadFileCount) })
            }
        }

        func onError(_ message: String) {
            DispatchQueue.main.async { [self] in
                guard let viewModel, viewModel.isSubscribed else { return }
                viewModel.isSubscribed = false
                viewModel.statusSubscription = nil
                viewModel.endpoints = []
                viewModel.peerStore?.sshPeers = []
                viewModel.peerStore?.quickConnectPeerIDs = []
                viewModel.setUnreadCount(0)
                guard !message.isEmpty else { return }
                // # Why this is classified rather than shown
                //
                // The kernel reports "the service is not started" as `os.ErrInvalid`, which reaches
                // this callback as `tailscale status recv: rpc error: code = Unknown desc = invalid
                // argument`. That is a transient lifecycle condition - it arrives when the page
                // subscribes during a start, a stop or a reload - and a modal quoting it told the
                // reader their Tailscale setup was broken with no action to take. It stays in the
                // log, and a genuine fault still raises the alert.
                let failure = StatusSubscriptionFailure.classify(message)
                failure.log("tailscale", message: message)
                if failure.deservesAlert {
                    viewModel.alert = AlertState(errorMessage: message)
                }
            }
        }

        private static func convertUpdate(_ status: TailscaleStatusUpdate) -> [TailscaleEndpointData] {
            status.endpoints.map(convertEndpoint)
        }

        private static func convertEndpoint(_ endpoint: TailscaleEndpointStatus) -> TailscaleEndpointData {
            TailscaleEndpointData(
                id: endpoint.endpointTag,
                endpointTag: endpoint.endpointTag,
                backendState: endpoint.backendState,
                stateText: endpoint.stateText,
                authURL: endpoint.authURL,
                networkName: endpoint.networkName,
                magicDNSSuffix: endpoint.magicDNSSuffix,
                selfPeer: endpoint.hasLocalPeer ? convertPeer(endpoint.localPeer) : nil,
                exitNode: endpoint.hasExitNode ? convertPeer(endpoint.exitNode) : nil,
                userGroups: endpoint.userGroups.map(convertUserGroup),
                keyAuth: endpoint.keyAuth,
                canShareFiles: endpoint.canShareFiles,
                waitingFileCount: endpoint.waitingFileCount,
                receivingFileCount: endpoint.receivingFileCount,
                unreadFileCount: endpoint.unreadFileCount
            )
        }

        private static func convertUserGroup(_ group: TailscaleUserGroup) -> TailscaleUserGroupData {
            TailscaleUserGroupData(
                id: group.userID,
                loginName: group.loginName,
                displayName: group.displayName,
                profilePicURL: group.profilePicURL,
                peers: group.peers.map(convertPeer)
            )
        }

        private static func convertPeer(_ peer: TailscalePeer) -> TailscalePeerData {
            TailscalePeerData(
                id: peer.dnsName.isEmpty ? peer.hostName : peer.dnsName,
                stableID: peer.stableID,
                hostName: peer.hostName,
                dnsName: peer.dnsName,
                os: peer.os,
                tailscaleIPs: peer.tailscaleIPs,
                sshHostKeys: peer.sshHostKeys,
                online: peer.online,
                exitNode: peer.exitNode,
                exitNodeOption: peer.exitNodeOption,
                shareeNode: peer.shareeNode,
                expired: peer.expired,
                active: peer.active,
                rxBytes: peer.rxBytes,
                txBytes: peer.txBytes,
                keyExpiry: peer.keyExpiry,
                lastSeen: peer.lastSeen,
                canReceiveFiles: peer.canReceiveFiles
            )
        }
    }
}
