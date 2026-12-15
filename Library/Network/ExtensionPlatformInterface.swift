import Foundation
import Libbox
import NetworkExtension
import os
import UserNotifications
#if os(macOS)
    import CoreWLAN
#endif
#if os(iOS) || os(tvOS)
    import DeviceKit
#endif

public class ExtensionPlatformInterface: NSObject, LibboxPlatformInterfaceProtocol, LibboxCommandServerHandlerProtocol {
    /// Whether the core has ever asked the system to route through this tunnel.
    ///
    /// Set once, at the first successful `setTunnelNetworkSettings`. A tunnel that is connected
    /// but never reached this point is the "connected, carries nothing" failure: the core
    /// started without a tun inbound, or the TUN could not be opened.
    /// Whether this process has successfully handed a TUN configuration to the system at least
    /// once since the current start attempt began.
    ///
    /// Written by the platform interface and read by `ExtensionProvider.startService` while it waits
    /// for the core to take the tunnel over, so access is serialised: an unguarded static Bool read
    /// and written from different threads is a data race even when the value is only a flag.
    private static let tunnelTakeoverLock = NSLock()
    private static var tunnelNetworkSettingsApplied = false

    public static var didApplyTunnelNetworkSettings: Bool {
        tunnelTakeoverLock.lock()
        defer { tunnelTakeoverLock.unlock() }
        return tunnelNetworkSettingsApplied
    }

    /// Clears the previous start attempt's success. Called at the beginning of a NEW tunnel start,
    /// not on a reload: a reused provider instance must not treat the old session's applied settings
    /// as proof that the new session installed any.
    public static func resetTunnelTakeoverCheck() {
        tunnelTakeoverLock.lock()
        defer { tunnelTakeoverLock.unlock() }
        tunnelNetworkSettingsApplied = false
    }

    static func markTunnelNetworkSettingsApplied() {
        tunnelTakeoverLock.lock()
        defer { tunnelTakeoverLock.unlock() }
        tunnelNetworkSettingsApplied = true
    }
    private static let logger = Logger(category: "ExtensionPlatformInterface")

    /// The MTU iOS gives the Personal Hotspot bridge that carries a tethered client's traffic.
    ///
    /// It is the widest frame any peer behind that bridge can receive, so it is also the only
    /// honest upper bound for an interface that may forward for those peers.
    private static let hotspotBridgeMTU = 1500

    /// The MTU the core itself uses when a Network Extension start carries none.
    ///
    /// `protocol/tun/inbound.go:772-783` resolves an unset `mtu` to 4064 under a Network Extension
    /// (4096 minus the utun header headroom); the platform settings must describe the same link or
    /// the system and the core disagree about the largest frame the interface carries. It is used
    /// when `auto_route` is off, where the hotspot clamp below does not apply because the tunnel
    /// does not forward for Personal Hotspot clients.
    private static let networkExtensionDefaultMTU = 4064

    private let tunnel: ExtensionProvider
    private var networkSettings: NEPacketTunnelNetworkSettings?

    init(_ tunnel: ExtensionProvider) {
        self.tunnel = tunnel
    }

    public func openTun(_ options: LibboxTunOptionsProtocol?, ret0_: UnsafeMutablePointer<Int32>?) throws {
        try runBlocking { [self] in
            try await openTun0(options, ret0_)
        }
    }

    private func openTun0(_ options: LibboxTunOptionsProtocol?, _ ret0_: UnsafeMutablePointer<Int32>?) async throws {
        guard let options else {
            throw NSError(domain: "ExtensionPlatformInterface", code: 0, userInfo: [NSLocalizedDescriptionKey: String(localized: "Nil options")])
        }
        guard let ret0_ else {
            throw NSError(domain: "ExtensionPlatformInterface", code: 0, userInfo: [NSLocalizedDescriptionKey: String(localized: "Nil return pointer")])
        }

        let prefs = tunnel.overridePreferences ?? ExtensionProvider.OverridePreferences()
        let autoRouteUseSubRangesByDefault = prefs.autoRouteUseSubRangesByDefault
        let excludeAPNsRoute = prefs.excludeAPNsRoute
        let excludeDefaultRoute = prefs.excludeDefaultRoute
        let systemProxyEnabled = prefs.systemProxyEnabled

        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        let autoRoute = options.getAutoRoute()

        // The utun's MTU is not private to this device.
        //
        // `include_all_networks` is the one mode in which iOS also routes Personal Hotspot
        // clients into this utun. In that mode the same interface fronts the 1500-byte
        // hotspot bridge, and the NIC MTU becomes the MSS this stack offers to every peer
        // behind it: a 9000-byte utun tells a client on a 1500-byte link to accept segments
        // that link can never deliver intact, and every non-TCP or MSS-ignoring peer on it
        // black-holes rather than negotiating around it. An interface that forwards for
        // others must not promise more than the narrowest link it forwards for.
        //
        // The decision is taken from the start options rather than from hotspot state:
        // iOS exposes no "I am serving a hotspot" signal, and the hotspot may be enabled
        // long after `setTunnelNetworkSettings` has run, at which point this value can no
        // longer be revised for the session.
        //
        // The clamp belongs to `auto_route`: Personal Hotspot forwarding only exists in the
        // mode that installs the default route. Without it the core's own MTU is the answer,
        // and the core resolves an unset value to 4064 under a Network Extension.
        let requestedMTU = Int(options.getMTU())
        var effectiveMTU = requestedMTU > 0 ? requestedMTU : (autoRoute ? Self.hotspotBridgeMTU : Self.networkExtensionDefaultMTU)
        if autoRoute, prefs.includeAllNetworks, effectiveMTU > Self.hotspotBridgeMTU {
            effectiveMTU = Self.hotspotBridgeMTU
        }
        settings.mtu = NSNumber(value: effectiveMTU)

        // DNS is a property of the utun, not of route installation.
        //
        // `dns_mode` is optional and `GetDNSMode` returns the *effective* mode: with
        // `auto_route=false` it is disabled unless the profile asked for it explicitly, so this
        // builds settings only when the core really will answer DNS on this interface. Gating
        // the assignment on `auto_route` (as this method used to) silently dropped an explicit
        // `dns_mode: hijack` from a split-route tunnel, leaving the phone without the DNS the
        // profile names. The match-domain handling below still depends on whether a default
        // route was installed, so assignment stays split between the two branches.
        var dnsSettings: NEDNSSettings?
        if options.getDNSMode()!.value != LibboxDNSModeDisabled {
            let dnsServerIterator = try options.getDNSServerAddress()
            var dnsServers: [String] = []
            while dnsServerIterator.hasNext() {
                dnsServers.append(dnsServerIterator.next())
            }
            if !dnsServers.isEmpty {
                dnsSettings = NEDNSSettings(servers: dnsServers)
            }
        }

        // The interface addresses are installed in both modes. `auto_route` decides which
        // ROUTES are installed, not whether the utun has an address: a Network Extension tunnel
        // with no address has no link for the core to read or write, and the phone shows a
        // connected VPN that carries nothing. Upstream fixed the same split in `f2c23a8`
        // ("Fix tun network settings when auto route is disabled") and `133244b` ("Configure
        // tun DNS servers without auto route").
        var ipv4Address: [String] = []
        var ipv4Mask: [String] = []
        var ipv4AddressPrefixes: [LibboxRoutePrefix] = []
        let ipv4AddressIterator = options.getInet4Address()!
        while ipv4AddressIterator.hasNext() {
            let ipv4Prefix = ipv4AddressIterator.next()!
            ipv4Address.append(ipv4Prefix.address()!.value)
            ipv4Mask.append(ipv4Prefix.mask()!.value)
            ipv4AddressPrefixes.append(ipv4Prefix)
        }

        var ipv6Address: [String] = []
        var ipv6Prefixes: [NSNumber] = []
        let ipv6AddressIterator = options.getInet6Address()!
        while ipv6AddressIterator.hasNext() {
            let ipv6Prefix = ipv6AddressIterator.next()!
            ipv6Address.append(ipv6Prefix.address()!.value)
            ipv6Prefixes.append(NSNumber(value: ipv6Prefix.prefix()))
        }

        if autoRoute {
            let ipv4Settings = NEIPv4Settings(addresses: ipv4Address, subnetMasks: ipv4Mask)
            var ipv4Routes: [NEIPv4Route] = []
            var ipv4ExcludeRoutes: [NEIPv4Route] = []

            let inet4RouteAddressIterator = options.getInet4RouteAddress()!
            if inet4RouteAddressIterator.hasNext() {
                while inet4RouteAddressIterator.hasNext() {
                    let ipv4RoutePrefix = inet4RouteAddressIterator.next()!
                    ipv4Routes.append(NEIPv4Route(destinationAddress: ipv4RoutePrefix.address()!.value, subnetMask: ipv4RoutePrefix.mask()!.value))
                }
            } else if autoRouteUseSubRangesByDefault {
                ipv4Routes.append(NEIPv4Route(destinationAddress: "1.0.0.0", subnetMask: "255.0.0.0"))
                ipv4Routes.append(NEIPv4Route(destinationAddress: "2.0.0.0", subnetMask: "254.0.0.0"))
                ipv4Routes.append(NEIPv4Route(destinationAddress: "4.0.0.0", subnetMask: "252.0.0.0"))
                ipv4Routes.append(NEIPv4Route(destinationAddress: "8.0.0.0", subnetMask: "248.0.0.0"))
                ipv4Routes.append(NEIPv4Route(destinationAddress: "16.0.0.0", subnetMask: "240.0.0.0"))
                ipv4Routes.append(NEIPv4Route(destinationAddress: "32.0.0.0", subnetMask: "224.0.0.0"))
                ipv4Routes.append(NEIPv4Route(destinationAddress: "64.0.0.0", subnetMask: "192.0.0.0"))
                ipv4Routes.append(NEIPv4Route(destinationAddress: "128.0.0.0", subnetMask: "128.0.0.0"))
            } else {
                ipv4Routes.append(NEIPv4Route.default())
            }

            #if os(iOS)
                // The addresses the core answers for itself (option `loopback_address`). A packet can
                // only reach the core if the system routes it to this interface, so each one needs an
                // explicit /32. They are appended regardless of which route shape was chosen above:
                // with `excludeDefaultRoute` there is no default route to catch them, and in the
                // sub-range shape the containing range is deliberately not the ones they fall in.
                //
                // iOS only. The switch that injects the address exists only here, and a macOS build
                // must not gain routes it did not install before: `loopback_address` in a user's own
                // configuration meant "the core knows about it", and that is what it still means on
                // macOS. Installing routes there is a behaviour change this feature did not ask for.
                if let inet4LoopbackIterator = options.getInet4LoopbackAddress() {
                    while inet4LoopbackIterator.hasNext() {
                        let address = inet4LoopbackIterator.next()
                        if !ipv4Routes.contains(where: { $0.destinationAddress == address }) {
                            ipv4Routes.append(NEIPv4Route(destinationAddress: address, subnetMask: "255.255.255.255"))
                        }
                    }
                }
            #endif

            let inet4RouteExcludeAddressIterator = options.getInet4RouteExcludeAddress()!
            while inet4RouteExcludeAddressIterator.hasNext() {
                let ipv4RoutePrefix = inet4RouteExcludeAddressIterator.next()!
                ipv4ExcludeRoutes.append(NEIPv4Route(destinationAddress: ipv4RoutePrefix.address()!.value, subnetMask: ipv4RoutePrefix.mask()!.value))
            }
            if excludeDefaultRoute, !ipv4Routes.isEmpty {
                if !ipv4ExcludeRoutes.contains(where: { it in
                    it.destinationAddress == "0.0.0.0" && it.destinationSubnetMask == "255.255.255.254"
                }) {
                    ipv4ExcludeRoutes.append(NEIPv4Route(destinationAddress: "0.0.0.0", subnetMask: "255.255.255.254"))
                }
            }
            let hasDefaultRoute = ipv4Routes.contains(where: {
                $0.destinationAddress == "0.0.0.0" && $0.destinationSubnetMask == "0.0.0.0"
            })
            let apnsRoute = NEIPv4Route(destinationAddress: "17.0.0.0", subnetMask: "255.0.0.0")
            func isAPNsRoute(_ route: NEIPv4Route) -> Bool {
                route.destinationAddress == apnsRoute.destinationAddress && route.destinationSubnetMask == apnsRoute.destinationSubnetMask
            }
            if excludeAPNsRoute, !ipv4Routes.isEmpty, !ipv4ExcludeRoutes.contains(where: isAPNsRoute) {
                ipv4ExcludeRoutes.append(apnsRoute)
            }
            #if os(iOS)
                // On iOS 27.3, APNs can miss the tunnel with only the default route.
                if #available(iOS 27.3, *), hasDefaultRoute, !ipv4Address.isEmpty,
                   tunnel.protocolConfiguration.includeAllNetworks, !tunnel.protocolConfiguration.excludeAPNs,
                   !ipv4Routes.contains(where: isAPNsRoute)
                {
                    let excluded = ipv4ExcludeRoutes.contains { route in
                        let mask = inet_addr(route.destinationSubnetMask) & inet_addr(apnsRoute.destinationSubnetMask)
                        return inet_addr(route.destinationAddress) & mask == inet_addr(apnsRoute.destinationAddress) & mask
                    }
                    if !excluded {
                        ipv4Routes.append(apnsRoute)
                    }
                }
            #endif

            ipv4Settings.includedRoutes = ipv4Routes
            ipv4Settings.excludedRoutes = ipv4ExcludeRoutes
            settings.ipv4Settings = ipv4Settings

            // The interface must not claim IPv6 when the core gave it no IPv6 address. The entry
            // decision in the core removes IPv6 addressing, routes and the hijack DNS address when every
            // local IPv6 destination is unreachable; an NEIPv6Settings with empty addresses - and the
            // default ::/0 route built below - would then advertise a family the tunnel cannot deliver.
            if !ipv6Address.isEmpty {
                let ipv6Settings = NEIPv6Settings(addresses: ipv6Address, networkPrefixLengths: ipv6Prefixes)
                var ipv6Routes: [NEIPv6Route] = []
                var ipv6ExcludeRoutes: [NEIPv6Route] = []

                let inet6RouteAddressIterator = options.getInet6RouteAddress()!
                if inet6RouteAddressIterator.hasNext() {
                    while inet6RouteAddressIterator.hasNext() {
                        let ipv6RoutePrefix = inet6RouteAddressIterator.next()!
                        ipv6Routes.append(NEIPv6Route(destinationAddress: ipv6RoutePrefix.address()!.value, networkPrefixLength: NSNumber(value: ipv6RoutePrefix.prefix())))
                    }
                } else if autoRouteUseSubRangesByDefault {
                    ipv6Routes.append(NEIPv6Route(destinationAddress: "100::", networkPrefixLength: 8))
                    ipv6Routes.append(NEIPv6Route(destinationAddress: "200::", networkPrefixLength: 7))
                    ipv6Routes.append(NEIPv6Route(destinationAddress: "400::", networkPrefixLength: 6))
                    ipv6Routes.append(NEIPv6Route(destinationAddress: "800::", networkPrefixLength: 5))
                    ipv6Routes.append(NEIPv6Route(destinationAddress: "1000::", networkPrefixLength: 4))
                    ipv6Routes.append(NEIPv6Route(destinationAddress: "2000::", networkPrefixLength: 3))
                    ipv6Routes.append(NEIPv6Route(destinationAddress: "4000::", networkPrefixLength: 2))
                    ipv6Routes.append(NEIPv6Route(destinationAddress: "8000::", networkPrefixLength: 1))
                } else {
                    ipv6Routes.append(NEIPv6Route.default())
                }

                #if os(iOS)
                    // The same host-route rule for IPv6, with the same platform gate. It is inside
                    // the `!ipv6Address.isEmpty` branch on purpose: an NEIPv6Settings without an
                    // address cannot deliver a packet, so advertising a /128 there would be a route
                    // to nowhere.
                    if let inet6LoopbackIterator = options.getInet6LoopbackAddress() {
                        while inet6LoopbackIterator.hasNext() {
                            let address = inet6LoopbackIterator.next()
                            if !ipv6Routes.contains(where: { $0.destinationAddress == address }) {
                                ipv6Routes.append(NEIPv6Route(destinationAddress: address, networkPrefixLength: 128))
                            }
                        }
                    }
                #endif

                let inet6RouteExcludeAddressIterator = options.getInet6RouteExcludeAddress()!
                while inet6RouteExcludeAddressIterator.hasNext() {
                    let ipv6RoutePrefix = inet6RouteExcludeAddressIterator.next()!
                    ipv6ExcludeRoutes.append(NEIPv6Route(destinationAddress: ipv6RoutePrefix.address()!.value, networkPrefixLength: NSNumber(value: ipv6RoutePrefix.prefix())))
                }

                if excludeDefaultRoute, !ipv6Routes.isEmpty {
                    if !ipv6ExcludeRoutes.contains(where: { it in
                        it.destinationAddress == "::" && it.destinationNetworkPrefixLength == 127
                    }) {
                        ipv6ExcludeRoutes.append(NEIPv6Route(destinationAddress: "::", networkPrefixLength: 127))
                    }
                }

                ipv6Settings.includedRoutes = ipv6Routes
                ipv6Settings.excludedRoutes = ipv6ExcludeRoutes
                settings.ipv6Settings = ipv6Settings
            }

            if !hasDefaultRoute {
                dnsSettings?.matchDomains = [""]
                dnsSettings?.matchDomainsNoSearch = true
            }
            settings.dnsSettings = dnsSettings
        } else {
            // `auto_route=false` means "do not install the default routes", not "do not create the
            // interface". The addresses, the DNS servers the core asked for and the MTU are still
            // properties of this utun; skipping them leaves the system with an addressless tunnel
            // (the phone then reports a connected VPN that carries nothing). This branch mirrors
            // upstream's `f2c23a8` ("Fix tun network settings when auto route is disabled").
            //
            // What is deliberately NOT installed is the default route or the core's `route_address`
            // list: the core only publishes those for the auto-route mode, and a split-route tunnel
            // must not capture traffic the user did not ask it to carry. Each configured address
            // still gets its connected subnet route, so the core's own DNS address and the
            // loopback addresses it answers for stay reachable.
            if !ipv4Address.isEmpty {
                let ipv4Settings = NEIPv4Settings(addresses: ipv4Address, subnetMasks: ipv4Mask)
                var ipv4Routes: [NEIPv4Route] = []
                for ipv4Prefix in ipv4AddressPrefixes where ipv4Prefix.prefix() < 32 {
                    var address = in_addr()
                    var mask = in_addr()
                    if inet_pton(AF_INET, ipv4Prefix.address()!.value, &address) == 1,
                       inet_pton(AF_INET, ipv4Prefix.mask()!.value, &mask) == 1
                    {
                        var maskedAddress = in_addr(s_addr: address.s_addr & mask.s_addr)
                        withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(INET_ADDRSTRLEN)) { buffer in
                            if let baseAddress = buffer.baseAddress,
                               inet_ntop(AF_INET, &maskedAddress, baseAddress, socklen_t(INET_ADDRSTRLEN)) != nil
                            {
                                ipv4Routes.append(NEIPv4Route(destinationAddress: String(cString: baseAddress), subnetMask: ipv4Prefix.mask()!.value))
                            }
                        }
                    }
                }
                #if os(iOS)
                    // The same `/32` rule as the auto-route branch, for the same reason: the core
                    // answers for these addresses itself, and with no default route the connected
                    // subnet above is the only thing that would otherwise carry them.
                    if let inet4LoopbackIterator = options.getInet4LoopbackAddress() {
                        while inet4LoopbackIterator.hasNext() {
                            let address = inet4LoopbackIterator.next()
                            if !ipv4Routes.contains(where: { $0.destinationAddress == address }) {
                                ipv4Routes.append(NEIPv4Route(destinationAddress: address, subnetMask: "255.255.255.255"))
                            }
                        }
                    }
                #endif
                ipv4Settings.includedRoutes = ipv4Routes
                settings.ipv4Settings = ipv4Settings
            }
            if !ipv6Address.isEmpty {
                let ipv6Settings = NEIPv6Settings(addresses: ipv6Address, networkPrefixLengths: ipv6Prefixes)
                #if os(iOS)
                    var ipv6Routes: [NEIPv6Route] = []
                    if let inet6LoopbackIterator = options.getInet6LoopbackAddress() {
                        while inet6LoopbackIterator.hasNext() {
                            let address = inet6LoopbackIterator.next()
                            if !ipv6Routes.contains(where: { $0.destinationAddress == address }) {
                                ipv6Routes.append(NEIPv6Route(destinationAddress: address, networkPrefixLength: 128))
                            }
                        }
                    }
                    if !ipv6Routes.isEmpty {
                        ipv6Settings.includedRoutes = ipv6Routes
                    }
                #endif
                settings.ipv6Settings = ipv6Settings
            }
            dnsSettings?.matchDomains = [""]
            dnsSettings?.matchDomainsNoSearch = true
            settings.dnsSettings = dnsSettings
        }

        if options.isHTTPProxyEnabled() {
            let proxySettings = NEProxySettings()
            let proxyServer = NEProxyServer(address: options.getHTTPProxyServer()!.value, port: Int(options.getHTTPProxyServerPort()))
            proxySettings.httpServer = proxyServer
            proxySettings.httpsServer = proxyServer
            if systemProxyEnabled {
                proxySettings.httpEnabled = true
                proxySettings.httpsEnabled = true
            }
            var bypassDomains: [String] = []
            let bypassDomainIterator = options.getHTTPProxyBypassDomain()!
            while bypassDomainIterator.hasNext() {
                bypassDomains.append(bypassDomainIterator.next())
            }
            if excludeAPNsRoute {
                if !bypassDomains.contains(where: { it in
                    it == "push.apple.com"
                }) {
                    bypassDomains.append("push.apple.com")
                }
            }
            if !bypassDomains.isEmpty {
                proxySettings.exceptionList = bypassDomains
            }
            var matchDomains: [String] = []
            let matchDomainIterator = options.getHTTPProxyMatchDomain()!
            while matchDomainIterator.hasNext() {
                matchDomains.append(matchDomainIterator.next())
            }
            if !matchDomains.isEmpty {
                proxySettings.matchDomains = matchDomains
            }
            settings.proxySettings = proxySettings
        }

        networkSettings = settings
        try await tunnel.setTunnelNetworkSettings(settings)
        // Recorded because "the tunnel is up but carries nothing" looks identical to a working
        // tunnel from the app: the NE session is connected, no error is thrown, and without an App
        // Group the app cannot read this process's log. Whether the core ever asked the system to
        // route through this interface is the one fact that separates the two.
        Self.markTunnelNetworkSettingsApplied()
        logInstalledSettings(settings, autoRoute: options.getAutoRoute(), prefs: prefs)

        // Direct transport first. A real utun descriptor is what the core has always consumed and
        // it is the only transport with no platform pumping cost, so both probes run before the
        // fallback is even considered. They are probes for a descriptor, not configuration
        // attempts: a utun whose batch options are refused is still a utun, and the Go side
        // degrades that in place instead of asking for a bridge.
        //
        // `forcePacketFlowFallback` is a Debug-only start option used to verify the fallback on a
        // device whose probes succeed. It is session-scoped, set only by `startTunnel` from that
        // call's options (never persisted), and false in Release, so the priority below is the
        // shipping behaviour.
        let forcedFallback = tunnel.debugForcePacketFlowFallback
        if !forcedFallback {
            if let tunFd = tunnel.packetFlow.value(forKeyPath: "socket.fileDescriptor") as? Int32 {
                ret0_.pointee = tunFd
                return
            }

            let tunFdFromLoop = LibboxGetTunnelFileDescriptor()
            if tunFdFromLoop != -1 {
                ret0_.pointee = tunFdFromLoop
                return
            }
        } else {
            tunnel.writeMessage("(packet-tunnel) PacketFlow fallback forced by the start option; both direct probes are skipped", level: .warn)
        }

        // Both probes failed, so this platform cannot hand over a utun descriptor. Before this
        // branch existed the start died here with "Missing file descriptor"; the Go side has had
        // a classification for the socketpair transport since T07 and no Swift producer for it.
        // The fallback is decided in place, in the same start: the settings installed above
        // (routes, DNS, proxy, MTU) apply to the bridge exactly as they would to a utun.
        let declaredMTU = Int(options.getMTU())
        let fallbackMTU = settings.mtu?.intValue ?? (declaredMTU > 0 ? declaredMTU : Self.hotspotBridgeMTU)
        try openPacketFlowFallback(mtu: fallbackMTU, ret0_)
    }


    /// Starts the PacketFlow fallback transport and answers with the core end of its socketpair.
    ///
    /// The socketpair is created by `PacketFlowBridge`; this method only decides when that is
    /// allowed (after both direct probes failed) and who owns the report. The bridge's failure
    /// callback carries the session the bridge was created for, so a pump left over from an
    /// earlier session cannot cancel the current one, and an active stop stays silent - the same
    /// rule libbox's own reporter goes through.
    ///
    /// A failure to create the socketpair is reported as the original `Missing file descriptor`
    /// error plus the bridge's reason: the user-visible outcome is the same failed start, and the
    /// log says which half failed.
    private func openPacketFlowFallback(mtu: Int, _ ret0_: UnsafeMutablePointer<Int32>) throws {
        let session = tunnel.currentTunnelFailureSession
        // The bridge owns a generation of its own: the Go layer filters stale TUN generations, but
        // a platform bridge replaced by a later open is invisible to it (HK-P1-03-R2).
        let generation = tunnel.beginPacketFlowFailureGeneration()
        let bridge = PacketFlowBridge(
            packetFlow: tunnel.packetFlow,
            mtu: mtu,
            onFailure: { [weak self] reason in
                guard let self else { return }
                self.tunnel.handlePlatformTunnelFailure(
                    session: session,
                    generation: generation,
                    source: String(localized: "PacketFlow fallback"),
                    reason: reason
                )
            },
            logLine: { [weak self] line in
                guard let self else { return }
                self.tunnel.writeMessage(line, level: .warn)
            }
        )
        do {
            let coreFileDescriptor = try bridge.start()
            tunnel.adoptPacketFlowBridge(bridge)
            ret0_.pointee = coreFileDescriptor
            tunnel.writeMessage(
                "(packet-tunnel) no direct tunnel descriptor was available; the PacketFlow fallback is carrying traffic (mtu \(mtu))",
                level: .warn
            )
        } catch {
            throw NSError(domain: "ExtensionPlatformInterface", code: 0, userInfo: [
                NSLocalizedDescriptionKey: "\(String(localized: "Missing file descriptor")): \(error.localizedDescription)",
            ])
        }
    }

    /// Records the tunnel as the system received it, once per session.
    ///
    /// Nothing else in the client reports what was actually installed: the profile's options,
    /// the platform's own decisions (`includeAllNetworks`, `excludeLocalNetworks`) and the
    /// clamping above all end up as one `NEPacketTunnelNetworkSettings`, and a report of "the
    /// tethered client has no connectivity" cannot be read without it.
    private func logInstalledSettings(_ settings: NEPacketTunnelNetworkSettings, autoRoute: Bool, prefs: ExtensionProvider.OverridePreferences) {
        let ipv4Addresses = settings.ipv4Settings?.addresses.joined(separator: ",") ?? "none"
        let ipv6Addresses = settings.ipv6Settings?.addresses.joined(separator: ",") ?? "none"
        let ipv4Included = settings.ipv4Settings?.includedRoutes?.count ?? 0
        let ipv4Excluded = settings.ipv4Settings?.excludedRoutes?.count ?? 0
        let ipv6Included = settings.ipv6Settings?.includedRoutes?.count ?? 0
        let ipv6Excluded = settings.ipv6Settings?.excludedRoutes?.count ?? 0
        let dnsServers = settings.dnsSettings?.servers.joined(separator: ",") ?? "none"
        let matchDomains = settings.dnsSettings?.matchDomains?.joined(separator: ",") ?? "none"
        let mtu = settings.mtu?.intValue ?? 0
        let summary = [
            "[tunnel] installed",
            "mtu=\(mtu)",
            "auto_route=\(autoRoute)",
            "ipv4_addrs=\(ipv4Addresses)",
            "ipv6_addrs=\(ipv6Addresses)",
            "ipv4=\(ipv4Included)/\(ipv4Excluded)",
            "ipv6=\(ipv6Included)/\(ipv6Excluded)",
            "dns=\(dnsServers)",
            "match_domains=\(matchDomains)",
            "include_all_networks=\(prefs.includeAllNetworks)",
        ].joined(separator: " ")
        tunnel.writeMessage(summary, level: .info)
    }

    public func usePlatformAutoDetectControl() -> Bool {
        false
    }

    public func autoDetectControl(_: Int32) throws {}

    public func findConnectionOwner(_ ipProtocol: Int32, sourceAddress: String?, sourcePort: Int32, destinationAddress: String?, destinationPort: Int32) throws -> LibboxConnectionOwner {
        #if os(macOS)
            if Variant.useSystemExtension {
                guard let sourceAddress, let destinationAddress else {
                    throw NSError(domain: "findConnectionOwner", code: 0, userInfo: [
                        NSLocalizedDescriptionKey: "Missing source or destination address",
                    ])
                }
                let owner = try RootHelperClient.shared.findConnectionOwner(
                    ipProtocol: ipProtocol,
                    sourceAddress: sourceAddress,
                    sourcePort: sourcePort,
                    destinationAddress: destinationAddress,
                    destinationPort: destinationPort
                )
                let result = LibboxConnectionOwner()
                result.userId = owner.userId
                result.userName = owner.userName
                result.setProcessPaths(owner.processPaths.toStringIterator())
                return result
            }
        #elseif JAILBREAK
            guard let sourceAddress, let destinationAddress else {
                throw NSError(domain: "findConnectionOwner", code: 0, userInfo: [
                    NSLocalizedDescriptionKey: "Missing source or destination address",
                ])
            }
            let owner = try ShellHelperClient.shared.findConnectionOwner(
                ipProtocol: ipProtocol,
                sourceAddress: sourceAddress,
                sourcePort: sourcePort,
                destinationAddress: destinationAddress,
                destinationPort: destinationPort
            )
            let result = LibboxConnectionOwner()
            result.userId = owner.userId
            result.userName = owner.userName
            result.setProcessPaths(owner.processPaths.toStringIterator())
            return result
        #endif
        throw NSError(domain: "ExtensionPlatformInterface", code: 0, userInfo: [NSLocalizedDescriptionKey: String(localized: "Not implemented")])
    }

    public func writeLog(_ message: String?) {
        guard let message else {
            return
        }
        tunnel.writeMessage(message)
    }

    private var nwMonitor: NWPathMonitor?
    private var lastNetworkPath: String?

    /// Guards the generation, the dedup key and the listener.
    ///
    /// These used to be queue-confined, which is what forced `retireInterfaceMonitor()` to enter
    /// `pathMonitorQueue` synchronously just to bump a counter. That queue is where callbacks run
    /// and where they call `updateDefaultInterface` synchronously into the core, so a wedged
    /// callback made the stop path wait with it. The lock is held only for the bookkeeping - never
    /// across a core call - so the stop path no longer waits for the monitor queue.
    private let monitorStateLock = NSLock()

    /// Serialises every delivery and the seed.
    ///
    /// `NWPathMonitor.start(queue:)` only promises that events are delivered on the queue; it does
    /// not promise a serial queue. `DispatchQueue.global()` is concurrent, so two path updates could
    /// run `onUpdateDefaultInterface` at once and interleave the two `listener.updateDefaultInterface`
    /// calls - the last of which decides the core's default interface. The queue is therefore a
    /// dedicated serial one for the callback bodies and the seed.
    private let pathMonitorQueue = DispatchQueue(label: "io.nekohasekai.sfa.path-monitor")

    /// Identifies the monitor a path callback belongs to, and bounds the first update.
    ///
    /// The rules live in `InterfaceMonitorStartup` - a Foundation-only type with no
    /// `NetworkExtension` import - so the failure paths can be driven in a test rather than only
    /// argued about here. See that file for why the bound and the generation check exist at all;
    /// this property is just the current value, guarded by `monitorStateLock` because retirement no
    /// longer runs on the queue.
    private var nwMonitorGeneration = InterfaceMonitorStartup.Generation()

    /// The listener a retirement has to tell that no default interface remains.
    ///
    /// Captured by `startDefaultInterfaceMonitor` and cleared by retirement, under the same lock as
    /// the generation, so the publish below uses the listener that belongs to the retired monitor.
    private var interfaceUpdateListener: LibboxInterfaceUpdateListenerProtocol?

    public func startDefaultInterfaceMonitor(_ listener: LibboxInterfaceUpdateListenerProtocol?) throws {
        guard let listener else {
            return
        }
        let monitor = NWPathMonitor()
        nwMonitor = monitor
        // The bump is under the state lock, not on `pathMonitorQueue`: retirement no longer enters
        // that queue, and a start racing a running callback must not be a data race on the counter.
        // The listener is stored in the same step so a retirement can tell exactly this listener
        // that the interface is gone.
        let generation: InterfaceMonitorStartup.Generation = {
            monitorStateLock.lock()
            defer { monitorStateLock.unlock() }
            interfaceUpdateListener = listener
            return nwMonitorGeneration.next()
        }()

        let semaphore = DispatchSemaphore(value: 0)
        // One closure for the monitor's whole life. The previous revision replaced the handler from
        // inside the first callback to avoid re-signalling the semaphore; the generation check does
        // that without mutating the handler from the queue it runs on.
        monitor.pathUpdateHandler = { path in
            guard InterfaceMonitorStartup.disposition(callback: generation,
                                                      current: self.currentGeneration()) == .publish
            else {
                return
            }
            self.onUpdateDefaultInterface(listener, path, generation: generation)
            semaphore.signal()
        }
        monitor.start(queue: pathMonitorQueue)

        // Seed from `currentPath` first, so the ordinary case does not wait at all: `NWPathMonitor`
        // populates `currentPath` before `start` returns, and it is `.unsatisfied` rather than invalid
        // when there is no usable path - which is exactly the airplane-mode state, and one
        // `getInterfaces()` already knows how to express (it returns an empty list for `.unsatisfied`).
        //
        // A network with no default interface is a legal state, not a failure to start. The listener is
        // told so and the tunnel continues to start; the callback above keeps it current if a path
        // appears later, which is what makes "airplane mode, then Wi-Fi on" recover.
        //
        // The seed runs ON the monitor queue: it is the same `lastNetworkPath` the callbacks mutate,
        // and a callback that started between `monitor.start` and this call would otherwise be a
        // concurrent writer.
        pathMonitorQueue.sync {
            onUpdateDefaultInterface(listener, monitor.currentPath, generation: generation)
        }

        // Then wait, briefly, for a real update to supersede the seed, and map the result through the
        // policy so the two meanings of "the wait ended" are stated once. The outcome is deliberately
        // not acted on: whether the update arrived or the wait timed out, the listener has a state and
        // startup proceeds. That is the whole fix - the wait is bounded, so there is no state in which
        // startup blocks forever on a callback that never comes.
        let signalled = semaphore.wait(timeout: .now() + InterfaceMonitorStartup.firstUpdateTimeout) == .success
        _ = InterfaceMonitorStartup.outcome(signalled: signalled)
    }

    /// The interface the path is actually using, not merely the first one it could use.
    ///
    /// `NWPath.availableInterfaces` is a list of interfaces the path CAN use, ordered by preference;
    /// it is not the interface the system selected. On a handover the list can still lead with the
    /// interface the device is leaving (Wi-Fi during the moment before the path moves to cellular),
    /// and taking `.first` would report that stale interface to the core - which then keeps dialling
    /// on a path the system no longer uses. `usesInterfaceType` is the API that answers which type
    /// the path is on, so the matching entry wins; `.first` remains only as a fallback for an
    /// interface type the three cases do not name.
    private func activeInterface(of path: Network.NWPath) -> Network.NWInterface? {
        let interfaces = path.availableInterfaces
        if path.usesInterfaceType(.wifi),
           let wifi = interfaces.first(where: { $0.type == .wifi }) {
            return wifi
        }
        if path.usesInterfaceType(.cellular),
           let cellular = interfaces.first(where: { $0.type == .cellular }) {
            return cellular
        }
        if path.usesInterfaceType(.wiredEthernet),
           let wired = interfaces.first(where: { $0.type == .wiredEthernet }) {
            return wired
        }
        return interfaces.first
    }

    private func currentGeneration() -> InterfaceMonitorStartup.Generation {
        monitorStateLock.lock()
        defer { monitorStateLock.unlock() }
        return nwMonitorGeneration
    }

    /// Whether `generation` is still the installed monitor's.
    ///
    /// Checked again immediately before each publish: retirement can happen between the callback's
    /// entry check and the core call, and the second check shortens that window. It cannot close it
    /// completely - a call already inside the core cannot be recalled, and waiting for it is the
    /// hang this ordering exists to avoid. A callback that wins the race publishes the interface it
    /// observed once; the retirement's own "no default interface" publish and the next start's seed
    /// follow it, so the stale value cannot become the resting state.
    private func isCurrent(_ generation: InterfaceMonitorStartup.Generation) -> Bool {
        monitorStateLock.lock()
        defer { monitorStateLock.unlock() }
        return nwMonitorGeneration.owns(generation)
    }

    private func onUpdateDefaultInterface(_ listener: LibboxInterfaceUpdateListenerProtocol, _ path: Network.NWPath, generation: InterfaceMonitorStartup.Generation) {
        let networkPath = describeNetworkPath(path)
        guard isCurrent(generation) else {
            return
        }
        listener.updateNetworkPath(networkPath)
        monitorStateLock.lock()
        guard nwMonitorGeneration.owns(generation) else {
            monitorStateLock.unlock()
            return
        }
        if networkPath == lastNetworkPath {
            monitorStateLock.unlock()
            return
        }
        lastNetworkPath = networkPath
        monitorStateLock.unlock()
        guard path.status != .unsatisfied,
              let defaultInterface = activeInterface(of: path)
        else {
            guard isCurrent(generation) else { return }
            listener.updateDefaultInterface("", interfaceIndex: -1, isExpensive: false, isConstrained: false)
            return
        }
        guard isCurrent(generation) else { return }
        listener.updateDefaultInterface(defaultInterface.name, interfaceIndex: Int32(defaultInterface.index), isExpensive: path.isExpensive, isConstrained: path.isConstrained)
    }

    private func describeNetworkPath(_ path: Network.NWPath) -> String {
        var components: [String] = []
        switch path.status {
        case .satisfied:
            components.append("satisfied")
        case .unsatisfied:
            components.append("unsatisfied(\(path.unsatisfiedReason))")
        case .requiresConnection:
            components.append("requiresConnection")
        @unknown default:
            components.append("unknown")
        }
        if !path.availableInterfaces.isEmpty {
            components.append("interfaces=" + path.availableInterfaces.map { "\($0.name)#\($0.index)/\($0.type)" }.joined(separator: ","))
        }
        // The interface the path is USING, not just the set it could use. A handover can keep the
        // available set identical (Wi-Fi still associated, cellular already up) while the path moves
        // from one to the other; without this component the dedup key would be unchanged and the
        // update would be suppressed - the core would keep the interface the device has left.
        if let activeInterface = activeInterface(of: path) {
            components.append("active=\(activeInterface.name)#\(activeInterface.index)/\(activeInterface.type)")
        }
        if !path.gateways.isEmpty {
            components.append("gateways=" + path.gateways.map { "\($0)" }.sorted().joined(separator: ","))
        }
        if path.supportsIPv4 {
            components.append("ipv4")
        }
        if path.supportsIPv6 {
            components.append("ipv6")
        }
        if path.supportsDNS {
            components.append("dns")
        }
        if path.isExpensive {
            components.append("expensive")
        }
        if path.isConstrained {
            components.append("constrained")
        }
        return components.joined(separator: " ")
    }

    public func closeDefaultInterfaceMonitor(_: LibboxInterfaceUpdateListenerProtocol?) throws {
        // One retirement for both call sites: the generation bump and the dedup-key clear happen
        // under the state lock (not on the callback queue), and the listener is told that no
        // default interface remains. Cancelling after that keeps the retired monitor from starting
        // a new callback; a callback already inside the core is documented in
        // `retireInterfaceMonitor()`.
        retireInterfaceMonitor()
        nwMonitor?.cancel()
        nwMonitor = nil
    }

    public func getInterfaces() throws -> LibboxNetworkInterfaceIteratorProtocol {
        guard let nwMonitor else {
            throw NSError(domain: "ExtensionPlatformInterface", code: 0, userInfo: [NSLocalizedDescriptionKey: String(localized: "NWMonitor not started")])
        }
        let path = nwMonitor.currentPath
        if path.status == .unsatisfied {
            return networkInterfaceArray([])
        }
        var interfaces: [LibboxNetworkInterface] = []
        for it in path.availableInterfaces {
            let interface = LibboxNetworkInterface()
            interface.name = it.name
            interface.index = Int32(it.index)
            switch it.type {
            case .wifi:
                interface.type = LibboxInterfaceTypeWIFI
            case .cellular:
                interface.type = LibboxInterfaceTypeCellular
            case .wiredEthernet:
                interface.type = LibboxInterfaceTypeEthernet
            default:
                interface.type = LibboxInterfaceTypeOther
            }
            interfaces.append(interface)
        }
        return networkInterfaceArray(interfaces)
    }

    class networkInterfaceArray: NSObject, LibboxNetworkInterfaceIteratorProtocol {
        private var iterator: IndexingIterator<[LibboxNetworkInterface]>
        init(_ array: [LibboxNetworkInterface]) {
            iterator = array.makeIterator()
        }

        private var nextValue: LibboxNetworkInterface?

        func hasNext() -> Bool {
            nextValue = iterator.next()
            return nextValue != nil
        }

        func next() -> LibboxNetworkInterface? {
            nextValue
        }
    }

    public func underNetworkExtension() -> Bool {
        true
    }

    public func underAppStore() -> Bool {
        Variant.underAppStore
    }

    public func includeAllNetworks() -> Bool {
        #if os(tvOS)
            return false
        #else
            return tunnel.overridePreferences?.includeAllNetworks ?? false
        #endif
    }

    public func clearDNSCache() {
        guard let networkSettings else {
            return
        }
        runBlocking {
            self.tunnel.reasserting = true
            defer { self.tunnel.reasserting = false }
            await withCheckedContinuation { continuation in
                self.tunnel.setTunnelNetworkSettings(nil) { _ in
                    continuation.resume()
                }
            }
            await withCheckedContinuation { continuation in
                self.tunnel.setTunnelNetworkSettings(networkSettings) { _ in
                    continuation.resume()
                }
            }
        }
    }

    public func readWIFIState() -> LibboxWIFIState? {
        #if os(iOS)
            let network = runBlocking {
                await NEHotspotNetwork.fetchCurrent()
            }
            guard let network else {
                return nil
            }
            return LibboxWIFIState(network.ssid, wifiBSSID: network.bssid)!
        #elseif os(macOS)
            if Variant.useSystemExtension {
                return UserServiceClient.shared.readWIFIState()
            }
            guard let interface = CWWiFiClient.shared().interface() else {
                return nil
            }
            guard let ssid = interface.ssid() else {
                return nil
            }
            guard let bssid = interface.bssid() else {
                return nil
            }
            return LibboxWIFIState(ssid, wifiBSSID: bssid)!
        #else
            return nil
        #endif
    }

    public func readWIFISSID() -> String? {
        #if os(iOS)
            return runBlocking {
                await NEHotspotNetwork.fetchCurrent()?.ssid
            }
        #elseif os(macOS)
            return CWWiFiClient.shared().interface()?.ssid()
        #else
            return nil
        #endif
    }

    public func connectSSHAgent(_ ret0_: UnsafeMutablePointer<Int32>?) throws {
        #if os(macOS)
            if Variant.useSystemExtension {
                guard let fd = UserServiceClient.shared.connectSSHAgent() else {
                    throw NSError(domain: "ExtensionPlatformInterface", code: -1, userInfo: [
                        NSLocalizedDescriptionKey: "Failed to connect to SSH agent",
                    ])
                }
                ret0_?.pointee = fd
                return
            }
        #endif
        throw NSError(domain: "ExtensionPlatformInterface", code: -1, userInfo: [
            NSLocalizedDescriptionKey: "SSH agent forwarding is not supported",
        ])
    }

    public func serviceStop() throws {
        tunnel.stopService()
    }

    public func serviceReload() throws {
        try runBlocking { [self] in
            try await tunnel.reloadService()
        }
    }

    public func getSystemProxyStatus() throws -> LibboxSystemProxyStatus {
        let status = LibboxSystemProxyStatus()
        guard let networkSettings else {
            return status
        }
        guard let proxySettings = networkSettings.proxySettings else {
            return status
        }
        if proxySettings.httpServer == nil {
            return status
        }
        status.available = true
        status.enabled = proxySettings.httpEnabled
        return status
    }

    public func setSystemProxyEnabled(_ isEnabled: Bool) throws {
        guard let networkSettings else {
            return
        }
        guard let proxySettings = networkSettings.proxySettings else {
            return
        }
        if proxySettings.httpServer == nil {
            return
        }
        if proxySettings.httpEnabled == isEnabled {
            return
        }
        // The installed settings must not record a switch the SYSTEM refused. Committing the value
        // first would make a retry with the same value return at the guard above and never reach the
        // system again, so the failure is undone before it is thrown.
        let previous = proxySettings.httpEnabled
        proxySettings.httpEnabled = isEnabled
        proxySettings.httpsEnabled = isEnabled
        networkSettings.proxySettings = proxySettings
        do {
            try runBlocking {
                try await self.tunnel.setTunnelNetworkSettings(networkSettings)
            }
        } catch {
            proxySettings.httpEnabled = previous
            proxySettings.httpsEnabled = previous
            networkSettings.proxySettings = proxySettings
            throw error
        }
    }

    public func triggerNativeCrash() throws {
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(200)) {
            fatalError("debug native crash")
        }
    }

    public func writeDebugMessage(_ message: String?) {
        guard let message else {
            return
        }
        Self.logger.debug("\(message, privacy: .public)")
    }

    /// Retires the interface-monitor generation without touching the monitor object.
    ///
    /// Split out of `reset()` for the teardown path in `ExtensionProvider.stopService`, which cannot
    /// always take `serviceLifecycleLock` - a reload may hold it across an unbounded core call, and
    /// waiting there stops `stopTunnel` from ever returning.
    ///
    /// The retirement deliberately does NOT enter `pathMonitorQueue`. The callbacks run on that
    /// queue and call `updateDefaultInterface` synchronously into the core, so a callback wedged
    /// inside the core would make `pathMonitorQueue.sync` wait forever - and this method is reached
    /// from `stopService()`, where that wait is the stop hang the extraction exists to narrow. The
    /// generation, the dedup key and the listener are guarded by `monitorStateLock`, so the bump is
    /// immediate even while a callback is executing.
    ///
    /// The consumer is told, outside the queue, that no default interface remains. A callback that
    /// was already past its checks may still publish the interface it observed once; that call
    /// cannot be recalled without waiting for it, and the next start's seed replaces it. This is the
    /// trade recorded in `docs/audits/2026-11-14-apple-ui-stability-closeout.md` §8 item 2b: a
    /// bounded teardown at the cost of one possible late publish, not an unbounded wait.
    ///
    /// `nwMonitor` itself is deliberately left alone: assigning or clearing it from outside the lock
    /// is the data race the lock exists to prevent, and an abandoned monitor whose generation is
    /// retired can no longer publish anything - its callbacks fail the generation check - so the
    /// observable damage is a monitor that outlives its owner by one teardown, not a corrupted one.
    func retireInterfaceMonitor() {
        monitorStateLock.lock()
        nwMonitorGeneration.retire()
        lastNetworkPath = nil
        let listener = interfaceUpdateListener
        interfaceUpdateListener = nil
        monitorStateLock.unlock()
        listener?.updateDefaultInterface("", interfaceIndex: -1, isExpensive: false, isConstrained: false)
    }

    func reset() {
        networkSettings = nil
        // The same generation bump as `closeDefaultInterfaceMonitor`, and for the same reason: this
        // is reached from `stopService()`, so it can land while a start's first callback is still
        // queued. It no longer runs on the monitor queue - see `retireInterfaceMonitor()` - because
        // that queue is where a wedged callback runs.
        //
        // This path runs after the caller closed the core service, so the final "no default
        // interface" publish is suppressed: the listener's Box is gone and a call into it would be
        // a use-after-stop. The generation bump still happens; nothing is delivered.
        monitorStateLock.lock()
        interfaceUpdateListener = nil
        monitorStateLock.unlock()
        retireInterfaceMonitor()
        nwMonitor?.cancel()
        nwMonitor = nil
        #if os(macOS)
            neighborCallbackListener?.invalidate()
            neighborCallbackListener = nil
            neighborCallbackHandler = nil
        #endif
    }

    public func send(_ notification: LibboxNotification?) throws {
        #if !os(tvOS)
            guard let notification else {
                return
            }
            #if os(macOS)
                if Variant.useSystemExtension {
                    try UserServiceClient.shared.sendNotification(notification)
                    return
                }
            #endif
            let center = UNUserNotificationCenter.current()
            let content = UNMutableNotificationContent()

            content.title = notification.title
            content.subtitle = notification.subtitle
            content.body = notification.body
            if !notification.openURL.isEmpty {
                content.userInfo["OPEN_URL"] = notification.openURL
                content.categoryIdentifier = "OPEN_URL"
            }
            content.interruptionLevel = .active
            let request = UNNotificationRequest(identifier: notification.identifier, content: content, trigger: nil)
            try runBlocking {
                #if !JAILBREAK
                    try await center.requestAuthorization(options: [.alert])
                #endif
                try await center.add(request)
            }
        #endif
    }

    public func cancelNotification(_ identifier: String?, typeID _: Int32) throws {
        #if !os(tvOS)
            guard let identifier else {
                return
            }
            #if os(macOS)
                if Variant.useSystemExtension {
                    try UserServiceClient.shared.cancelNotification(identifier)
                    return
                }
            #endif
            let center = UNUserNotificationCenter.current()
            center.removePendingNotificationRequests(withIdentifiers: [identifier])
            center.removeDeliveredNotifications(withIdentifiers: [identifier])
        #endif
    }

    #if os(macOS)
        private var neighborCallbackListener: NSXPCListener?
        private var neighborCallbackHandler: NeighborCallbackHandler?
    #endif

    public func startNeighborMonitor(_ listener: LibboxNeighborUpdateListenerProtocol?) throws {
        #if os(macOS)
            guard let listener else { return }
            if Variant.useSystemExtension {
                let handler = NeighborCallbackHandler(listener)
                let xpcListener = NSXPCListener.anonymous()
                xpcListener.delegate = handler
                xpcListener.resume()
                try RootHelperClient.shared.startNeighborMonitor(
                    callbackEndpoint: xpcListener.endpoint
                )
                neighborCallbackListener = xpcListener
                neighborCallbackHandler = handler
                return
            }
        #endif
    }

    public func registerMyInterface(_ name: String?) {
        #if os(macOS)
            guard let name, !name.isEmpty else { return }
            if Variant.useSystemExtension {
                try? RootHelperClient.shared.registerMyInterface(name: name)
            }
        #endif
    }

    public func closeNeighborMonitor(_: LibboxNeighborUpdateListenerProtocol?) throws {
        #if os(macOS)
            if Variant.useSystemExtension {
                try? RootHelperClient.shared.closeNeighborMonitor()
                neighborCallbackListener?.invalidate()
                neighborCallbackListener = nil
                neighborCallbackHandler = nil
                return
            }
        #endif
    }

    public func localDNSTransport() -> (any LibboxLocalDNSTransportProtocol)? {
        nil
    }

    public func systemCertificates() -> (any LibboxStringIteratorProtocol)? {
        nil
    }

    public func usePlatformShell() -> Bool {
        #if os(macOS)
            return Variant.useSystemExtension
        #elseif JAILBREAK
            return true
        #else
            return false
        #endif
    }

    public func checkPlatformShell() throws {
        #if os(macOS) || JAILBREAK
            _ = try ShellHelperClient.shared.getVersion()
        #else
            throw NSError(domain: "ExtensionPlatformInterface", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "SSH server is not supported",
            ])
        #endif
    }

    public func openShellSession(_ user: LibboxPlatformUser?, command: String?, environ: (any LibboxStringIteratorProtocol)?, term: String?, rows: Int32, cols: Int32) throws -> any LibboxShellSessionProtocol {
        #if os(macOS) || JAILBREAK
            guard let user else {
                throw NSError(domain: "ExtensionPlatformInterface", code: -1, userInfo: [
                    NSLocalizedDescriptionKey: "missing user",
                ])
            }
            let command = command ?? ""
            let term = term ?? ""
            let envStrings = environ?.toArray() ?? []

            let groups = user.groups()?.toArray() ?? []
            let payload = PlatformUserPayload(
                username: user.username,
                uid: user.uid,
                gid: user.gid,
                homeDir: user.homeDir,
                shell: user.shell,
                groups: groups
            )

            let (fileHandle, handle) = try ShellHelperClient.shared.openShellSession(
                user: payload,
                command: command,
                environ: envStrings,
                term: term,
                rows: rows,
                cols: cols
            )

            return RootHelperShellSession(fileHandle: fileHandle, handle: handle)
        #else
            throw NSError(domain: "ExtensionPlatformInterface", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "SSH server is not supported",
            ])
        #endif
    }

    public func readSystemSSHHostKey(_ error: NSErrorPointer) -> String {
        #if os(macOS) || JAILBREAK
            do {
                return try ShellHelperClient.shared.readSystemSSHHostKey()
            } catch let keyError {
                error?.pointee = keyError as NSError
                return ""
            }
        #else
            error?.pointee = NSError(domain: "ExtensionPlatformInterface", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "not supported on this platform",
            ])
            return ""
        #endif
    }

    public func lookupSFTPServer(_ error: NSErrorPointer) -> String {
        #if JAILBREAK
            return JailbreakConfiguration.sftpServerPath
        #else
            error?.pointee = NSError(domain: "ExtensionPlatformInterface", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "lookupSFTPServer is not supported on Apple platforms",
            ])
            return ""
        #endif
    }

    public func tailscaleHostname() -> String {
        #if os(iOS) || os(tvOS)
            return Device.current.safeDescription
        #else
            return ""
        #endif
    }

    public func usePlatformBridge() -> Bool {
        #if os(macOS)
            return Variant.useSystemExtension
        #elseif JAILBREAK
            return true
        #else
            return false
        #endif
    }

    public func createBridge(_ options: LibboxBridgeOptions?) throws -> any LibboxBridgeSessionProtocol {
        #if os(macOS) || JAILBREAK
            guard let options else {
                throw NSError(domain: "ExtensionPlatformInterface", code: -1, userInfo: [
                    NSLocalizedDescriptionKey: "createBridge: missing options",
                ])
            }
            let handshake = try ShellHelperClient.shared.createBridgeService(
                bridgeName: options.bridgeName,
                mtu: options.mtu,
                inet4Port: options.inet4Port,
                inet6Port: options.inet6Port,
                interfaceName: options.interface
            )
            let tunFd = dup(handshake.fileHandle.fileDescriptor)
            guard tunFd >= 0 else {
                let dupErrno = errno
                try? ShellHelperClient.shared.closeBridgeService(handle: handshake.handle)
                throw NSError(domain: "ExtensionPlatformInterface", code: Int(dupErrno), userInfo: [
                    NSLocalizedDescriptionKey: "dup bridge tun fd: \(String(cString: strerror(dupErrno)))",
                ])
            }
            try? handshake.fileHandle.close()
            return BridgeServiceSession(
                fileDescriptor: tunFd,
                name: handshake.name,
                inet6Active: handshake.inet6Active,
                handle: handshake.handle
            )
        #else
            throw NSError(domain: "ExtensionPlatformInterface", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "bridge is not supported on this platform",
            ])
        #endif
    }

    public func usePlatformAutoRedirect() -> Bool {
        false
    }

    public func createAutoRedirect(_: Data?, handler _: (any LibboxAutoRedirectHandlerProtocol)?) throws -> any LibboxAutoRedirectSessionProtocol {
        throw NSError(domain: "ExtensionPlatformInterface", code: -1, userInfo: [
            NSLocalizedDescriptionKey: "auto redirect is not supported on Apple platforms",
        ])
    }

    #if os(macOS) || JAILBREAK
        private class BridgeServiceSession: NSObject, LibboxBridgeSessionProtocol {
            private let tunFileDescriptor: Int32
            private let tunName: String
            private let tunInet6Active: Bool
            private let handle: String

            init(fileDescriptor: Int32, name: String, inet6Active: Bool, handle: String) {
                tunFileDescriptor = fileDescriptor
                tunName = name
                tunInet6Active = inet6Active
                self.handle = handle
            }

            func fileDescriptor() -> Int32 {
                tunFileDescriptor
            }

            // LibboxBridgeSessionProtocol requires the boxed result: Go declares
            // BridgeSession.Name as returning *StringBox so the value does not travel in
            // gomobile's packed result frame. The AIDL handshake still carries a plain
            // String, so it is wrapped here rather than changing that contract.
            func name() -> LibboxStringBox? {
                let nameBox = LibboxStringBox()
                nameBox.value = tunName
                return nameBox
            }

            func inet6Active() -> Bool {
                tunInet6Active
            }

            func setEgress(_ interfaceName: String?) throws {
                try ShellHelperClient.shared.setBridgeEgress(handle: handle, egress: interfaceName ?? "")
            }

            func close() throws {
                try? ShellHelperClient.shared.closeBridgeService(handle: handle)
                Darwin.close(tunFileDescriptor)
            }
        }
    #endif

    public func lookupUser(_ username: String?) throws -> LibboxPlatformUser {
        #if os(macOS) || JAILBREAK
            guard let username else {
                throw NSError(domain: "ExtensionPlatformInterface", code: -1, userInfo: [
                    NSLocalizedDescriptionKey: "lookupUser: username is required",
                ])
            }
            guard let pw = getpwnam(username) else {
                throw NSError(domain: "ExtensionPlatformInterface", code: -1, userInfo: [
                    NSLocalizedDescriptionKey: "user not found: \(username)",
                ])
            }
            let result = LibboxPlatformUser()
            result.username = String(cString: pw.pointee.pw_name)
            result.uid = Int32(pw.pointee.pw_uid)
            result.gid = Int32(pw.pointee.pw_gid)
            result.homeDir = String(cString: pw.pointee.pw_dir)
            if let shellPtr = pw.pointee.pw_shell {
                result.shell = String(cString: shellPtr)
            }

            var ngroups: Int32 = 64
            var groupIDs = [Int32](repeating: 0, count: Int(ngroups))
            var rc = groupIDs.withUnsafeMutableBufferPointer { buffer in
                getgrouplist(username, Int32(bitPattern: pw.pointee.pw_gid), buffer.baseAddress, &ngroups)
            }
            if rc == -1 {
                groupIDs = [Int32](repeating: 0, count: Int(ngroups))
                rc = groupIDs.withUnsafeMutableBufferPointer { buffer in
                    getgrouplist(username, Int32(bitPattern: pw.pointee.pw_gid), buffer.baseAddress, &ngroups)
                }
            }
            if rc == -1 {
                throw NSError(domain: "ExtensionPlatformInterface", code: -1, userInfo: [
                    NSLocalizedDescriptionKey: "getgrouplist failed for \(username)",
                ])
            }
            result.setGroups(Array(groupIDs.prefix(Int(ngroups))).toInt32Iterator())
            return result
        #else
            throw NSError(domain: "ExtensionPlatformInterface", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "SSH server is not supported",
            ])
        #endif
    }
}

#if os(macOS)
    private class NeighborCallbackHandler: NSObject, NSXPCListenerDelegate, NeighborTableListenerProtocol {
        private let listener: LibboxNeighborUpdateListenerProtocol

        init(_ listener: LibboxNeighborUpdateListenerProtocol) {
            self.listener = listener
        }

        func listener(_: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
            let exportedInterface = NSXPCInterface(with: NeighborTableListenerProtocol.self)
            RootHelperXPC.configureListenerInterface(exportedInterface)
            newConnection.exportedInterface = exportedInterface
            newConnection.exportedObject = self
            newConnection.resume()
            return true
        }

        func updateNeighborTable(entries: NSArray) {
            let iterator = NeighborEntryArrayIterator(entries)
            listener.updateNeighborTable(iterator)
        }
    }

    private class NeighborEntryArrayIterator: NSObject, LibboxNeighborEntryIteratorProtocol {
        private var entries: [NeighborEntryResult]
        private var index = 0

        init(_ array: NSArray) {
            entries = array.compactMap { $0 as? NeighborEntryResult }
        }

        func hasNext() -> Bool {
            index < entries.count
        }

        func next() -> LibboxNeighborEntry? {
            guard index < entries.count else { return nil }
            let result = entries[index]
            index += 1
            let entry = LibboxNeighborEntry()
            entry.address = result.address
            entry.macAddress = result.macAddress
            entry.hostname = result.hostname
            return entry
        }
    }
#endif
