import Foundation
import Libbox
import NetworkExtension
import os.log
#if os(iOS)
    import UserNotifications
    import WidgetKit
#endif
#if os(macOS)
    import CoreLocation
#endif

open class ExtensionProvider: NEPacketTunnelProvider {
    private static let logger = Logger(category: "ExtensionProvider")
    #if os(iOS)
        /// Serial off-callback queue for terminal metadata retries and notice-ledger
        /// reservations. The synchronous Go terminal callback never waits on either lock.
        private static let memoryFuseNoticeQueue = DispatchQueue(
            label: "top.jiejie12131.jiejiebox.memory-fuse-notice", qos: .userInitiated
        )
    #endif

    private let stateLock = NSLock()
    private var storedCommandServer: CommandServer?
    public private(set) var commandServer: CommandServer? {
        get {
            stateLock.lock()
            defer {
                stateLock.unlock()
            }
            return storedCommandServer
        }
        set {
            stateLock.lock()
            defer {
                stateLock.unlock()
            }
            storedCommandServer = newValue
        }
    }

    private lazy var platformInterface = ExtensionPlatformInterface(self)
    private var storedTunnelOptions: [String: NSObject]?
    public var tunnelOptions: [String: NSObject]? {
        get {
            stateLock.lock()
            defer {
                stateLock.unlock()
            }
            return storedTunnelOptions
        }
        set {
            stateLock.lock()
            defer {
                stateLock.unlock()
            }
            storedTunnelOptions = newValue
        }
    }

    private var startOptionsURL: URL?

    /// Decides what a core failure report may do to this tunnel session (HK-P1-03).
    ///
    /// libbox calls the reporter at most once per tunnel generation, but the platform owns two
    /// things the Go side cannot see: whether the session is stopping, and whether the report
    /// belongs to a session this provider has already left. Both are decided here before
    /// `cancelTunnelWithError` is allowed to run. See `TunnelFailureTakeover` for the rule.
    private let tunnelFailureGate = TunnelFailureGate()

    #if os(iOS)
        /// iOS-only optional memory-fuse path, independent from the TUN failure reporter/gate:
        /// numeric footprint, no string reason, no apply deferral. The generated Go binding
        /// adapter is separate; until it is actually installed this capability is NOT enabled.
        private let memoryFuseGate = MemoryFuseTerminalGate()
        private let memoryFuseProtection = MemoryFuseProtectionStore()
        private var memoryFuseReporter: MemoryFuseReporter?
    #endif

    /// The reporter handed to libbox for the current session.
    ///
    /// Retained here as well as inside the Go proxy so the Swift object cannot be collected while
    /// the command server is still able to call it.
    private var tunFailureReporter: TunFailureReporter?

    /// Whether this session's starts should force the PacketFlow fallback.
    ///
    /// Set from the Debug-only start option by `startTunnel` and never persisted: the snapshot is
    /// written without it, so a later start with no options cannot inherit it (HK-P2-03). Release
    /// keeps it false because the option is only consumed under `#if DEBUG`.
    private(set) var debugForcePacketFlowFallback = false

    /// The PacketFlow fallback transport, when the direct descriptor probes both failed (HK-P1-04).
    ///
    /// Owned by the provider, not the platform interface, because the stop order is the provider's:
    /// the core closes its device first and this pump second. Guarded because `openTun` runs on a
    /// core goroutine while `stopService` can arrive from another.
    private let packetFlowBridgeLock = NSLock()
    private var packetFlowBridge: PacketFlowBridge?

    /// Latest optional fallback memory gate supplied by the owner, retained across bridge reloads
    /// in the same tunnel session. `retiredGeneration` makes a delayed offer from an older owner
    /// generation a stale rejection even after the latest policy was cleared for a new session.
    /// The bridge itself owns the live gate and changes it only on its serial queue.
    private let packetFlowMemoryLock = NSLock()
    private var packetFlowMemoryPolicy: PacketFlowMemoryPolicy?
    private var packetFlowMemoryRetiredGeneration: UInt64 = 0

    /// Identifies this tunnel SESSION, not this process.
    ///
    /// A reload keeps it - the TUN, the Box and the process are the same. A new session gets a new
    /// one, so a receipt from a previous session is recognisable as belonging to a tunnel that no
    /// longer exists. That is the third identity the app needs: the request, the body it applied and
    /// the tunnel that applied it.
    private var tunnelSessionID = UUID().uuidString

    /// The platform settings the system last installed for this tunnel.
    ///
    /// Set after every successful apply, and the reason a settings-only change can be detected at
    /// all: the profile document is byte-identical, the core answers "already runs this document",
    /// and only a rebuild reinstalls the routes and proxy the platform owns. Nil before the first
    /// apply - see `PlatformSettingsPolicy.change(from:to:)` for why that is not a rebuild.
    private var appliedPlatformSettings: PlatformSettingsSnapshot?

    /// Serialises the service lifecycle so a teardown cannot overlap a start.
    ///
    /// # Why this is needed, and why it is not an actor
    ///
    /// The core reaches `stopService()` **synchronously from a gRPC handler goroutine**, not from a
    /// NetworkExtension entry point: `ExtensionPlatformInterface.serviceStop()` calls
    /// `tunnel.stopService()` on whatever thread is running the handler. `stopTunnel` calls it too, on
    /// the tunnel's task. Nothing serialised those two, and the damage is not the double call itself:
    ///
    ///   * `stopService()` ends in `platformInterface.reset()`, which cancels and nils `nwMonitor`.
    ///     A reload's `startService()` installs a **fresh** monitor in
    ///     `ExtensionPlatformInterface.startDefaultInterfaceMonitor`, and that method blocks on a
    ///     semaphore until the monitor's first path update - so the window between "the new monitor is
    ///     assigned" and "the new monitor has delivered" is not short. A `reset()` landing in it
    ///     cancels the live monitor, and the next `getInterfaces()` throws "NWMonitor not started" with
    ///     nothing to repair it.
    ///   * Two concurrent `stopService()` calls run `reset()` twice over the same four unsynchronised
    ///     statements.
    ///
    /// Reachability does not rest on whether NetworkExtension permits its own callbacks to overlap,
    /// which is why this is fixed rather than listed as device-only: the gRPC path is an independent
    /// thread by construction, and a reload can be in flight while it arrives.
    ///
    /// A lock rather than an actor or a state machine, because the protected region is a direct call
    /// into the core plus a handful of assignments - there is nothing to suspend on, so the smallest
    /// correct mechanism is the one that adds no new lifecycle concept.
    private let serviceLifecycleLock = NSLock()
    /// Bumped by every start attempt and by every stop. A start that is about to wait for the tunnel
    /// takeover compares it after each sleep, so a stop is not blocked behind that wait and a stopped
    /// attempt cannot be mistaken for the current one.
    ///
    /// Guarded by `serviceGenerationLock`, **not** by `serviceLifecycleLock`. The split exists so the
    /// teardown path can invalidate an in-flight start without waiting for that start's core call to
    /// return - which is the whole point of the bounded teardown below. Lock order is one way only:
    /// `serviceLifecycleLock` may be held while this one is taken, never the reverse, and this one is
    /// only ever held for a counter bump.
    private let serviceGenerationLock = NSLock()
    private var serviceLifecycleGeneration: UInt64 = 0

    /// Claims the next lifecycle generation.
    private func bumpServiceGeneration() -> UInt64 {
        serviceGenerationLock.lock()
        defer { serviceGenerationLock.unlock() }
        serviceLifecycleGeneration &+= 1
        return serviceLifecycleGeneration
    }

    private func currentServiceGeneration() -> UInt64 {
        serviceGenerationLock.lock()
        defer { serviceGenerationLock.unlock() }
        return serviceLifecycleGeneration
    }

    #if os(iOS)
        /// The takeover check runs once per NEW start attempt. It is reset when a fresh tunnel session
        /// starts (never on a reload), so a reused provider instance cannot accept the previous
        /// session's applied settings as evidence for the new one.
        private var tunnelTakeoverChecked = false
    #endif

    /// The address the switch asks the tunnel to answer for locally.
    ///
    /// One constant, in one place: the core merges whatever the platform lists, and the Apple
    /// Network Extension installs a host route for the same list, so the two halves cannot drift
    /// by editing one of them.
    public static let localSigningLoopbackAddress = "10.7.0.1"

    public struct OverridePreferences {
        public var includeAllNetworks: Bool = false
        public var systemProxyEnabled: Bool = true
        public var excludeDefaultRoute: Bool = false
        public var autoRouteUseSubRangesByDefault: Bool = false
        public var excludeAPNsRoute: Bool = false
        /// The local signing loopback switch. Startup options only: false for every build that
        /// does not send the key, which is every non-iOS one.
        public var localSigningLoopback: Bool = false
    }

    public var overridePreferences: OverridePreferences?
    #if os(iOS)
        /// The device-axis observer: the display and lock notifications, reported to the core.
        ///
        /// Created once per tunnel process, in `startTunnel`, and torn down once, in `stopTunnel`
        /// before the command server is closed. `reloadService()` does not touch it.
        private var screenStateObserver: ScreenStateObserver?

        /// Starts the observer, once.
        ///
        /// Called only from `startTunnel`. A reload restarts the service inside the same command
        /// server, so re-creating the observer there would register the notifications a second time
        /// and hand the core two independent device axes; the guard makes that impossible even if a
        /// second caller appears. A failure to register is reported rather than swallowed: without
        /// the notifications the device axis falls back to the NetworkExtension sleep/wake pair
        /// alone, which on iOS enters the pause and never lifts it.
        private func startScreenStateObserver() {
            guard screenStateObserver == nil, let commandServer else {
                return
            }
            let observer = ScreenStateObserver(commandServer: commandServer) { [weak self] in
                self?.profileUpdater?.check()
            }
            let result = observer.start()
            guard result.isStarted else {
                writeMessage("(packet-tunnel) screen state observer: could not register \(result.failedNotificationNames.joined(separator: ", ")); the device axis is driven by sleep/wake only")
                return
            }
            screenStateObserver = observer
        }

        /// Stops the observer and releases both registrations.
        ///
        /// Idempotent, and safe to call when nothing was ever registered.
        private func stopScreenStateObserver() {
            screenStateObserver?.cancel()
            screenStateObserver = nil
        }
    #endif
    #if os(iOS) || os(tvOS)
        private var profileUpdater: ExtensionProfileUpdater?
    #endif

    private func applyStartOptions(_ options: [String: NSObject]) throws {
        try ApplicationLocale.apply(options["locale"] as? String)
        tunnelOptions = options
        overridePreferences = OverridePreferences(
            includeAllNetworks: (options["includeAllNetworks"] as? NSNumber)?.boolValue ?? false,
            systemProxyEnabled: (options["systemProxyEnabled"] as? NSNumber)?.boolValue ?? true,
            excludeDefaultRoute: (options["excludeDefaultRoute"] as? NSNumber)?.boolValue ?? false,
            autoRouteUseSubRangesByDefault: (options["autoRouteUseSubRangesByDefault"] as? NSNumber)?.boolValue ?? false,
            excludeAPNsRoute: (options["excludeAPNsRoute"] as? NSNumber)?.boolValue ?? false,
            localSigningLoopback: (options["localSigningLoopback"] as? NSNumber)?.boolValue ?? false
        )
    }

    private func platformMetadata() -> String {
        var metadata: [String: Any] = [:]
        #if !os(tvOS)
            var networkExtension: [String: Any] = [
                "includeAllNetworks": protocolConfiguration.includeAllNetworks,
                "excludeLocalNetworks": protocolConfiguration.excludeLocalNetworks,
                "enforceRoutes": protocolConfiguration.enforceRoutes,
            ]
            if #available(iOS 16.4, macOS 13.3, *) {
                networkExtension["excludeAPNs"] = protocolConfiguration.excludeAPNs
                networkExtension["excludeCellularServices"] = protocolConfiguration.excludeCellularServices
            }
            if #available(iOS 17.4, macOS 14.4, *) {
                networkExtension["excludeDeviceCommunication"] = protocolConfiguration.excludeDeviceCommunication
            }
            metadata["networkExtension"] = networkExtension
        #endif
        if let overridePreferences {
            metadata["profileOverride"] = [
                "systemProxyEnabled": overridePreferences.systemProxyEnabled,
                "excludeDefaultRoute": overridePreferences.excludeDefaultRoute,
                "autoRouteUseSubRangesByDefault": overridePreferences.autoRouteUseSubRangesByDefault,
                "excludeAPNsRoute": overridePreferences.excludeAPNsRoute,
                "localSigningLoopback": overridePreferences.localSigningLoopback,
            ]
        }
        return PlatformMetadata.json(metadata)
    }

    private func persistStartOptions(_ options: [String: NSObject]) throws {
        guard let startOptionsURL else {
            return
        }
        let data = try ExtensionStartOptions.encode(options)
        try data.write(to: startOptionsURL, options: .atomic)
    }

    private func loadPersistedStartOptions() throws -> [String: NSObject]? {
        guard let startOptionsURL, FileManager.default.fileExists(atPath: startOptionsURL.path) else {
            return nil
        }
        let data = try Data(contentsOf: startOptionsURL)
        // HK-P2-03-R2: a snapshot written before the Debug keys were stripped may still carry one.
        // Scrub it at the read boundary, before anything can merge or read it.
        let decoded = try ExtensionStartOptions.decode(data)
        let scrubbed = ExtensionStartOptions.withoutDebugOptions(decoded)
        if scrubbed.count != decoded.count {
            // Old snapshots may contain a previously persisted recovery token or Debug key. Rewrite
            // the sanitized form on disk as part of this attempt, not only in the returned value.
            try persistStartOptions(scrubbed)
        }
        return scrubbed
    }

    private func resolveStartOptions(_ startOptions: [String: NSObject]?) async throws -> [String: NSObject] {
        if let startOptions, startOptions["configContent"] as? String != nil {
            return ExtensionStartOptions.resolve(explicit: startOptions, persisted: nil)
        }
        let persistedOptions: [String: NSObject]?
        do {
            persistedOptions = try loadPersistedStartOptions()
        } catch {
            throw ExtensionStartupError("(packet-tunnel) error: load start options: \(error.localizedDescription)")
        }
        if let persistedOptions {
            var options = ExtensionStartOptions.resolve(explicit: startOptions, persisted: persistedOptions)
            #if os(iOS) || os(tvOS)
                do {
                    let profileID = await SharedPreferences.selectedProfileID.get()
                    if let profile = try await ProfileManager.get(profileID), profile.type != .icloud {
                        options["configContent"] = try await NSString(string: profile.readAsync())
                        options["profileID"] = NSNumber(value: profileID)
                    }
                } catch {
                    Self.logger.error("read profile failed, using snapshot: \(error.localizedDescription, privacy: .public)")
                }
            #endif
            return options
        }
        throw ExtensionStartupError("(packet-tunnel) error: missing start options")
    }

    #if os(macOS)
        private var xpcListener: NSXPCListener!
        private var xpcService: CommandXPCService!
        private var locationManager: CLLocationManager?
        private var locationDelegate: stubLocationDelegate?
    #endif

    override public init() {
        prepareCrashSignalHandlers()
        #if os(macOS)
            if Variant.useSystemExtension {
                NativeCrashReporter.installForCurrentProcess(
                    basePath: FileManager.default.homeDirectoryForCurrentUser
                        .appendingPathComponent("NativeCrash")
                )
            } else {
                NativeCrashReporter.installForCurrentProcess()
            }
        #else
            NativeCrashReporter.installForCurrentProcess()
        #endif
        reinstallCrashSignalHandlers()
        super.init()
    }

    /// Process-information sources this extension can actually serve.
    ///
    /// These are capability facts, not preferences. The core chooses its searcher/resolver before
    /// the first apply, so a plain iOS extension must say it has neither source instead of letting
    /// the historical unconditional wrapper claim turn every process-rule miss into a Swift
    /// `Not implemented` error (or a native sysctl lookup).
    private static var connectionOwnerProcessSearchMode: Int32 {
        #if os(macOS)
            if Variant.useSystemExtension {
                return PlatformProcessSearchPlatform
            }
            // Ordinary macOS App Extension: the platform callback throws "Not implemented"; the
            // native Darwin connection-owner searcher remains the legal fallback on macOS.
            return PlatformProcessSearchNativeFallback
        #elseif JAILBREAK
            // ShellHelperClient serves the ownership query on jailbroken iOS.
            return PlatformProcessSearchPlatform
        #else
            // Plain iOS/tvOS has neither a working platform callback nor a native sysctl lookup.
            return PlatformProcessSearchUnsupported
        #endif
    }

    /// The neighbor-monitor source this extension can actually serve.
    ///
    /// `startNeighborMonitor` only starts a monitor for a macOS System Extension. Every other
    /// Apple build used to report success without installing anything; declare that fact so the
    /// router either uses the native resolver or installs no resolver at all.
    private static var neighborResolverProcessSearchMode: Int32 {
        #if os(macOS)
            if Variant.useSystemExtension {
                return PlatformProcessSearchPlatform
            }
            // Ordinary macOS App Extension: do not claim the no-op platform monitor. The native
            // Darwin neighbor resolver (route socket + lease files) remains available.
            return PlatformProcessSearchNativeFallback
        #elseif JAILBREAK
            // Apple's startNeighborMonitor has no JAILBREAK implementation; do not claim it.
            // The native route-socket resolver remains the fallback on a jailbroken system.
            return PlatformProcessSearchNativeFallback
        #else
            // Plain iOS/tvOS: no platform monitor and no legal native neighbor source.
            return PlatformProcessSearchUnsupported
        #endif
    }

    override open func startTunnel(options startOptions: [String: NSObject]?) async throws {
        var startOptionsForResolution = startOptions
        #if os(iOS)
            // Safety boundary BEFORE persisted start options, the kernel, or provider state is
            // touched. On-Demand launches normally have nil options and cannot pass a protected
            // or fused record. A token is accepted only from THIS explicit start call and is
            // consumed atomically from the durable App-Group record.
            var memoryFuseSession: UInt64 = 0
            let memoryFuseProtectionID: String?
            if MemoryFusePolicy.consumerIntegrationEnabled {
                let memoryFuseAuthorization = try memoryFuseProtection.authorizeExtensionStart(explicitOptions: startOptions)
                switch memoryFuseAuthorization {
                case let .armedFreshSession(session), let .recoveredByManualToken(session, _):
                    memoryFuseProtectionID = session
                }
                // The token was consumed by the gate. It must not enter effective options, the
                // in-memory provider configuration, reloads or the persisted start snapshot.
                startOptionsForResolution?.removeValue(forKey: MemoryFusePolicy.recoveryOptionKey)
            } else {
                memoryFuseProtectionID = nil
            }
        #endif
        // A new tunnel session, even when the platform reuses this provider instance.
        tunnelSessionID = UUID().uuidString
        appliedPlatformSettings = nil
        // Re-arm the failure rule before anything can fail, and make sure no pump from the
        // previous session is still running. A start that is itself superseded bumps the session
        // again, so its reporter can no longer cancel the newer one.
        let failureSession = tunnelFailureGate.beginSession()
        #if os(iOS)
            if MemoryFusePolicy.consumerIntegrationEnabled {
                memoryFuseSession = memoryFuseGate.beginSession()
                if let memoryFuseProtectionID {
                    memoryFuseGate.setProtectionSessionID(memoryFuseProtectionID, session: memoryFuseSession)
                }
            }
        #endif
        debugForcePacketFlowFallback = false
        stopPacketFlowBridge()
        retirePacketFlowMemoryForNewSession()

        let basePath: String
        let workingPath: String
        let tempPath: String

        #if os(macOS)
            if Variant.useSystemExtension {
                let containerURL = FileManager.default.homeDirectoryForCurrentUser
                basePath = containerURL.path
                workingPath = containerURL.appendingPathComponent("Working").path
                tempPath = containerURL.appendingPathComponent("Temp").path
            } else {
                basePath = FilePath.sharedDirectory.relativePath
                workingPath = FilePath.workingDirectory.relativePath
                tempPath = FilePath.cacheDirectory.relativePath
            }
        #else
            basePath = FilePath.sharedDirectory.relativePath
            workingPath = FilePath.workingDirectory.relativePath
            tempPath = FilePath.cacheDirectory.relativePath
        #endif

        startOptionsURL = URL(fileURLWithPath: basePath).appendingPathComponent(ExtensionStartOptions.snapshotFileName)
        #if os(iOS)
            // Legacy recovery-key cleanup is optional and only on the enabled iOS NE path. The
            // flag-false/non-iOS ordinary start must not read an old snapshot here: a corrupt
            // legacy file cannot block a valid explicit configuration.
            if let startOptionsURL {
                try ExtensionStartOptions.scrubPersistedSnapshotIfEnabled(
                    at: startOptionsURL,
                    enabled: MemoryFusePolicy.consumerIntegrationEnabled
                )
            }
        #endif

        #if os(macOS)
            if Variant.useSystemExtension {
                let socketPath = basePath + "/command.sock"
                let machServiceName = AppConfiguration.systemExtensionMachServiceName
                xpcService = CommandXPCService(socketPath: socketPath)
                xpcListener = NSXPCListener(machServiceName: machServiceName)
                xpcListener.delegate = xpcService
            }
        #endif

        // HK-P2-03-R2: the Debug acceptance values are read from THIS call's explicit options,
        // before and independently of resolution. `resolveStartOptions` strips both the explicit
        // and the persisted side before merging, so a snapshot written by an older build can never
        // supply a value here or become effective below.
        #if DEBUG
            let debugOptions = ExtensionStartOptions.explicitDebugOptions(startOptions)
        #else
            let debugOptions = ExtensionStartOptions.DebugOptions()
        #endif
        let effectiveOptions = try await resolveStartOptions(startOptionsForResolution)
        debugForcePacketFlowFallback = debugOptions.forcePacketFlowFallback
        try applyStartOptions(effectiveOptions)
        if effectiveOptions["configContent"] == nil {
            throw ExtensionStartupError("(packet-tunnel) error: missing configContent in tunnel options")
        }
        // The start RECORD is committed after the start succeeds, not before it.
        //
        // It used to be written here, so a profile that failed to start still became the document
        // `On-Demand` would start from: the running tunnel kept the old configuration while the disk
        // promised the new one, and the next start without explicit options read the failed one. A
        // record is evidence that a document is what runs, and evidence is written by the party that
        // established it - see the commit after `startTunnel0()` below.
        #if os(tvOS)
            let commandServerListenPort = (effectiveOptions["commandServerPort"] as? NSNumber)?.int32Value ?? 0
            let commandServerSecret = effectiveOptions["commandServerSecret"] as? String ?? ""
        #else
            let commandServerListenPort: Int32 = 0
            let commandServerSecret = ""
        #endif

        #if os(macOS)
            let oomKillerEnabled = (effectiveOptions["oomKillerEnabled"] as? NSNumber)?.boolValue ?? false
            let oomMemoryLimitMB = (effectiveOptions["oomMemoryLimitMB"] as? NSNumber)?.int64Value ?? 0
            let oomKillerDisabled = !((effectiveOptions["oomKillerKillConnections"] as? NSNumber)?.boolValue ?? false)
        #else
            let oomKillerEnabled = true
            let oomMemoryLimitMB: Int64 = 0
            let oomKillerDisabled = false
        #endif

        let options = SetupOptions(
            basePath: basePath,
            workingPath: workingPath,
            tempPath: tempPath,
            crashReportSource: "NetworkExtension",
            platformMetadata: platformMetadata(),
            commandServerListenPort: commandServerListenPort,
            commandServerSecret: commandServerSecret,
            logMaxLines: 3000,
            debug: Variant.inDebug,
            oomKillerEnabled: oomKillerEnabled,
            oomKillerDisabled: oomKillerDisabled,
            oomMemoryLimit: oomMemoryLimitMB * 1024 * 1024,
            powerReportEnabled: (effectiveOptions["powerReportEnabled"] as? NSNumber)?.boolValue
                ?? DiagnosticDefaults.powerReportEnabled
        )

        do {
            try setup(options)
        } catch {
            throw ExtensionStartupError("(packet-tunnel) error: setup service: \(error.localizedDescription)")
        }
        promoteOOMDraft()
        discardPowerReportDraft()

        do {
            commandServer = try newCommandServer(platformInterface, platformInterface)
        } catch {
            throw ExtensionStartupError("(packet-tunnel): create command server error: \(error.localizedDescription)")
        }
        // The reporter is attached BEFORE the server starts serving: `commandServer.start()` is
        // the only call in this start that can open the TUN, and an engine that fails during the
        // first apply must already have somewhere to report. It is attached explicitly rather
        // than inferred from the platform interface because the FFI callback surface cannot see
        // a conformance the Swift object adds beyond `PlatformInterface`.
        let reporter = TunFailureReporter(provider: self, session: failureSession)
        commandServer?.setTunFailureGenerationReporter(reporter)
        tunFailureReporter = reporter
        // Declare the real process-information sources BEFORE the server starts or applies
        // anything. The generated proxy cannot expose a capability added in Swift, so this is an
        // explicit bound-client call. The declaration belongs to this server (reloads and
        // rule-set updates keep it); a replacement server declares again before its first use.
        commandServer?.setPlatformProcessSearchCapability(
            Self.connectionOwnerProcessSearchMode,
            Self.neighborResolverProcessSearchMode
        )
        #if os(iOS)
            if MemoryFusePolicy.consumerIntegrationEnabled {
                let memoryReporter = MemoryFuseReporter(
                    session: memoryFuseSession,
                    bindSink: { [weak self] session, generation in
                        self?.handleMemoryFuseBinding(session: session, generation: generation)
                    },
                    sink: { [weak self] session, generation, footprintBytes in
                        self?.handleMemoryFuseReport(session: session, generation: generation, footprintBytes: footprintBytes) ?? false
                    }
                )
                memoryFuseReporter = memoryReporter
                // REV5+ requires both bind and report on one generated host protocol. Inert while
                // the consumer switch is false: no reporter is constructed or registered at all.
                commandServer?.setIOSMemoryFuseReporter(memoryReporter)
            }
        #endif
        #if DEBUG
            // Device acceptance: there is no product way to make the core fail a TUN on demand, so
            // a Debug build can inject the same report the reporter would deliver. Two calls 100 ms
            // apart exercise the duplicate rule; a stop before the delay exercises the silence rule;
            // a restart before it exercises the stale-session rule. Release has no such path.
            scheduleDebugTunnelFailureInjection(
                session: failureSession,
                after: debugOptions.injectTunnelFailureAfterSeconds
            )
        #endif

        #if os(iOS)
            // The App Group is what lets this process and the app share a container. A re-signed
            // build whose profile does not grant it runs here with a private one: the tunnel and
            // the VPN work (the configuration arrives in the start options), but the app's
            // statistics and command channel cannot reach this process, and the command socket
            // lives in this process's own temporary directory.
            //
            // Saying so is the difference between "the statistics are broken" and "this build's
            // signature cannot give me statistics".
            if FilePath.isUsingProcessLocalDirectory {
                writeMessage(
                    "(packet-tunnel) the App Group is unavailable to this build; running with a private container. VPN traffic works, but the app's statistics and command channel cannot reach this process. Re-sign with a provisioning profile that grants the group to restore them.",
                    level: .info
                )
            }
        #endif

        // Everything from here to the end of this function is the start TRANSACTION, and it is
        // wrapped so that a failure unwinds what it created instead of leaving it live.
        //
        // Before this, every failure below threw without releasing anything. `commandServer` was
        // left created and - after `start()` returned - listening on `command.pb`, with the Go side's
        // power-report worker and OOM recorder already running and nothing left to stop them. On
        // macOS the XPC listener had been resumed, so the app's command channel pointed at a server
        // whose service never started and which no `stopTunnel` would be told about.
        //
        // # Why a `do/catch` and not `defer` plus a flag
        //
        // The successful path must NOT unwind, and a `catch` says that in the shape of the code
        // rather than in a boolean. On failure the order is the one `stopTunnel` uses, for the same
        // reason: the observer first (it publishes into the server), then the service, then the
        // server, then the platform interface.
        do {
            try await startTunnel0()
            // Now - and only now - the candidate is what runs, so the record may name it. A failed
            // write does not fail the tunnel: it runs, and the next On-Demand start uses the previous
            // record. That is the "committed but not persisted" state, reported rather than hidden.
            do {
                try persistStartOptions(effectiveOptions)
            } catch {
                writeMessage(
                    "(packet-tunnel) the applied start options could not be saved; the next On-Demand start will use the previous record: \(error.localizedDescription)",
                    level: .error
                )
            }
            #if os(macOS)
                if Variant.useSystemExtension {
                    xpcService.markServiceReady()
                }
            #endif
            #if os(iOS)
                if #available(iOS 18.0, *) {
                    ControlCenter.shared.reloadControls(ofKind: ExtensionProfile.controlKind)
                }
            #endif
        } catch {
            #if os(macOS)
                if Variant.useSystemExtension {
                    xpcService.markServiceNotReady(error)
                }
            #endif
            unwindFailedStart()
            throw error
        }
    }

    /// The half of `startTunnel` that runs once the command server exists.
    ///
    /// Split out so the caller can hold the whole thing in one `do/catch`: there is no way to write
    /// that block around the inline version without either indenting the entire function or giving
    /// the failures a shared label.
    private func startTunnel0() async throws {
        guard let commandServer else {
            throw ExtensionStartupError("(packet-tunnel): command server was not created")
        }
        do {
            try commandServer.start()
        } catch {
            throw ExtensionStartupError("(packet-tunnel): start command server error: \(error.localizedDescription)")
        }

        #if os(macOS)
            if Variant.useSystemExtension {
                xpcListener.resume()
                Self.logger.info("set Command Server")
                xpcService.commandServer = commandServer
            }
        #endif

        _ = try await startService()
        #if os(iOS)
            // Close the commit window: once a fuse won, never announce the tunnel as ready.
            // This gate exists only on the enabled iOS NE path. With the feature off no reporter
            // exists, no fuse can win, and the historical success path is untouched.
            if MemoryFusePolicy.consumerIntegrationEnabled, let memoryFuseReporter {
                if !memoryFuseGate.markStartPublished(session: memoryFuseReporter.session) {
                    throw MemoryFusePolicy.terminalError()
                }
            }
        #endif
        writeMessage("(packet-tunnel): Here I stand")
        #if os(iOS) || os(tvOS)
            let profileUpdater = ExtensionProfileUpdater(self)
            self.profileUpdater = profileUpdater
            profileUpdater.check()
        #endif
        #if os(iOS)
            startScreenStateObserver()
        #endif
    }

    /// Releases what a failed `startTunnel` created, in the order `stopTunnel` releases it.
    ///
    /// Idempotent and safe when only part of the start ran: every step tolerates its resource being
    /// absent. `commandServer` is cleared last, so the closing calls can still reach it.
    ///
    /// This is not a substitute for `stopTunnel` - it deliberately does not touch the XPC listener or
    /// the location manager, which belong to the macOS entry points and are torn down there - it only
    /// guarantees that a throw leaves no live command server, no registered notifications and no
    /// platform state pointing at a service that never started.
    ///
    /// It uses the *blocking* `stopService()`: by the time this runs, `startService` has already
    /// returned, so the lifecycle lock is released and there is nothing to be bounded against. The
    /// bounded variant exists for `stopTunnel`, where a reload may still hold it.
    private func unwindFailedStart() {
        #if os(iOS)
            if MemoryFusePolicy.consumerIntegrationEnabled {
                if let reporter = memoryFuseReporter {
                    _ = memoryFuseGate.beginStop(session: reporter.session)
                }
                memoryFuseReporter = nil
            }
        #endif
        #if os(iOS)
            stopScreenStateObserver()
        #endif
        stopService()
        commandServer?.close()
        commandServer = nil
        tunFailureReporter = nil
    }

    func writeMessage(_ message: String, level: LogLevel = .error) {
        if let commandServer {
            commandServer.writeMessage(Int32(level.rawValue), message)
        }
    }

    // MARK: - Tunnel failure takeover (HK-P1-03)

    /// The session a resource created right now belongs to.
    ///
    /// The PacketFlow bridge captures this when it starts, so a bridge left over from an earlier
    /// session cannot cancel the one that is current when its failure arrives.
    var currentTunnelFailureSession: UInt64 {
        tunnelFailureGate.currentSession()
    }

    /// Allocates the generation a PacketFlow bridge created right now reports under.
    ///
    /// A new TUN open (including a platform-settings rebuild inside the same session) calls this
    /// before it creates its bridge, so the bridge replaced by that open can no longer cancel the
    /// service that replaced it.
    func beginPacketFlowFailureGeneration() -> UInt64 {
        tunnelFailureGate.beginPlatformBridgeGeneration()
    }

    /// A report from libbox's own reporter.
    ///
    /// The report may arrive on a core goroutine, so the decision is taken under the gate's lock
    /// and the NetworkExtension call is made after it is released. Only `.cancel` reaches
    /// `cancelTunnelWithError`; every other outcome is a log line, because a stop the user asked
    /// for must not surface as a failure. The generation is the one libbox's claim accepted: a
    /// callback delayed past a rebuild carries the old number and is dropped here instead of
    /// consuming the rebuilt service's one report (HK-P1-03-R3).
    func handleTunnelFailure(session: UInt64, generation: Int64, source: String, reason: String) {
        let decision = tunnelFailureGate.decideCoreReport(
            session: session,
            generation: generation,
            source: source,
            reason: reason
        )
        if decision == .deferred {
            // The apply has not adopted the generation it publishes yet, so this report cannot be
            // judged now: the generation it names may be the one the apply is replacing, and the
            // platform has no way to tell until the apply returns. It is judged then
            // (`closeFailureApplyWindow`), where an old number is stale by construction.
            writeMessage("(packet-tunnel) a tunnel failure arrived during an apply; it is judged after the apply adopts its generation (\(source)): \(reason)", level: .debug)
            return
        }
        applyTunnelFailureDecision(decision, source: source, reason: reason)
    }

    /// A report from the platform's own PacketFlow bridge.
    ///
    /// It carries the generation it was created under, which is the one check the Go layer cannot
    /// make for it: the Go bridge only reports for the tunnel generation it is bound to.
    func handlePlatformTunnelFailure(session: UInt64, generation: UInt64, source: String, reason: String) {
        let decision = tunnelFailureGate.decidePlatformReport(
            session: session,
            generation: generation,
            source: source,
            reason: reason
        )
        if decision == .deferred {
            // The rebuild creates the replacement bridge inside the apply that is in flight, so
            // this report names the bridge being replaced. It is judged once that apply has
            // adopted its bridge generation (`closeFailureApplyWindow`).
            writeMessage("(packet-tunnel) a fallback failure arrived during an apply; it is judged after the apply adopts its bridge generation (\(source)): \(reason)", level: .debug)
            return
        }
        applyTunnelFailureDecision(decision, source: source, reason: reason)
    }

    private func applyTunnelFailureDecision(_ decision: TunnelFailureTakeover.Decision, source: String, reason: String) {
        switch decision {
        case .cancel:
            let headline = String(localized: "The VPN tunnel stopped unexpectedly")
            let message = "\(headline) (\(source)): \(reason)"
            writeMessage("(packet-tunnel) \(message)", level: .error)
            Self.logger.error("tunnel failure: \(message, privacy: .public)")
            // The system shows this error in the VPN settings and the app can read it from
            // `NEVPNConnection`; the log line above is the same fact for the in-app log. The
            // tunnel is NOT restarted here: the next start is the existing On-Demand policy.
            cancelTunnelWithError(NSError(domain: "ExtensionProvider", code: -1, userInfo: [
                NSLocalizedDescriptionKey: message,
            ]))
        case .dropStaleSession:
            writeMessage("(packet-tunnel) ignored a tunnel failure from an earlier session (\(source)): \(reason)", level: .debug)
        case .dropStaleGeneration:
            writeMessage("(packet-tunnel) ignored a tunnel failure from a replaced tunnel generation (\(source)): \(reason)", level: .debug)
        case .dropStopping:
            writeMessage("(packet-tunnel) tunnel failure during an active stop, not cancelled (\(source)): \(reason)", level: .debug)
        case .dropAlreadyReported:
            writeMessage("(packet-tunnel) ignored a duplicate tunnel failure (\(source)): \(reason)", level: .debug)
        case .deferred:
            // `handleTunnelFailure` intercepts a deferred report before this point: it is judged by
            // `closeFailureApplyWindow` once the apply has adopted a generation. Reaching here
            // would mean that intercept was bypassed, so the report is logged and not acted on.
            writeMessage("(packet-tunnel) a deferred tunnel failure reached the decision path with no apply to judge it (\(source)): \(reason)", level: .debug)
        }
    }

    #if DEBUG
        /// Arms the Debug-only failure injection controlled by `injectTunnelFailureAfterSeconds`.
        ///
        /// The value comes from the explicit start options of this `startTunnel` call only; it is
        /// stripped before the options are persisted, so the next option-less start cannot re-arm
        /// it (HK-P2-03). Nothing in a Release build references the key.
        private func scheduleDebugTunnelFailureInjection(session: UInt64, after seconds: Double) {
            guard seconds > 0 else {
                return
            }
            writeMessage("(packet-tunnel) DEBUG: a tunnel failure will be injected in \(seconds)s", level: .warn)
            for attempt in 0 ..< 2 {
                DispatchQueue.main.asyncAfter(deadline: .now() + seconds + Double(attempt) * 0.1) { [weak self] in
                    guard let self else { return }
                    // The injection stands in for a core report from the TUN running now, so it
                    // carries the generation libbox published for it.
                    self.handleTunnelFailure(
                        session: session,
                        generation: self.commandServer?.currentTunnelGeneration() ?? 0,
                        source: "injected",
                        reason: "debug injection \(attempt + 1)"
                    )
                }
            }
        }
    #endif

    // MARK: - PacketFlow fallback (HK-P1-04)

    /// Takes ownership of the fallback transport started by `openTun`.
    ///
    /// A previous bridge is stopped first: a reload that reopens the TUN creates a new pump, and
    /// two pumps reading the same `NEPacketTunnelFlow` would split the system's packets between
    /// them.
    func adoptPacketFlowBridge(_ bridge: PacketFlowBridge) {
        packetFlowBridgeLock.lock()
        let previous = packetFlowBridge
        packetFlowBridge = bridge
        packetFlowBridgeLock.unlock()
        if let previous, previous !== bridge {
            previous.stop()
        }
        if let policy = currentPacketFlowMemoryPolicy() {
            // The policy is stored independently of bridge lifetime; applying it after adoption
            // covers an update that raced the start/initial-policy snapshot. Version ordering in
            // the bridge makes a re-application of the same version an idempotent `.unchanged`.
            _ = bridge.applyMemoryPolicy(policy)
        }
    }

    /// Stops and releases the fallback transport. Idempotent and safe when none was started.
    func stopPacketFlowBridge() {
        packetFlowBridgeLock.lock()
        let bridge = packetFlowBridge
        packetFlowBridge = nil
        packetFlowBridgeLock.unlock()
        bridge?.stop()
    }

    // MARK: - Optional PacketFlow memory control (M09 S3)

    private func currentPacketFlowBridge() -> PacketFlowBridge? {
        packetFlowBridgeLock.lock()
        defer { packetFlowBridgeLock.unlock() }
        return packetFlowBridge
    }

    func currentPacketFlowMemoryPolicy() -> PacketFlowMemoryPolicy? {
        packetFlowMemoryLock.lock()
        defer { packetFlowMemoryLock.unlock() }
        return packetFlowMemoryPolicy
    }

    /// Drops the gate state for a NEW tunnel session while remembering the highest owner
    /// generation ever accepted. Delayed offers from that session are stale generation rejects
    /// even before the new session's owner has published its first policy. A reload inside the
    /// same session intentionally does not call this, so its latest gate follows the new bridge.
    private func retirePacketFlowMemoryForNewSession() {
        packetFlowMemoryLock.lock()
        if let policy = packetFlowMemoryPolicy {
            packetFlowMemoryRetiredGeneration = max(packetFlowMemoryRetiredGeneration, policy.generation)
        }
        packetFlowMemoryPolicy = nil
        packetFlowMemoryLock.unlock()
    }

    /// Optional receiver entry for a Go/libbox owner. The provider accepts only a valid,
    /// strictly newer offer within the current owner generation (or a newer generation), stores
    /// it as latest, then asks the current fallback bridge to change its serial-queue state.
    /// If no fallback exists the policy is still stored for the next bridge and reports applied
    /// = false; this never manufactures a bridge or affects the direct utun path.
    @discardableResult
    func updatePacketFlowMemoryPolicy(_ policy: PacketFlowMemoryPolicy) -> PacketFlowMemoryApplyResult {
        func rejected(_ reason: PacketFlowMemoryApplyReason, current: PacketFlowMemoryPolicy?) -> PacketFlowMemoryApplyResult {
            PacketFlowMemoryApplyResult(
                accepted: false,
                applied: false,
                reason: reason,
                policyGeneration: policy.generation,
                policyVersion: policy.version,
                bridgeGeneration: 0,
                appliedPolicyGeneration: current?.generation ?? 0,
                appliedPolicyVersion: current?.version ?? 0
            )
        }
        guard policy.isValid else {
            return rejected(.invalidPolicy, current: currentPacketFlowMemoryPolicy())
        }
        packetFlowMemoryLock.lock()
        if policy.generation <= packetFlowMemoryRetiredGeneration {
            let current = packetFlowMemoryPolicy
            packetFlowMemoryLock.unlock()
            return rejected(.staleGeneration, current: current)
        }
        if let current = packetFlowMemoryPolicy {
            if policy.generation < current.generation {
                packetFlowMemoryLock.unlock()
                return rejected(.staleGeneration, current: current)
            }
            if policy.generation == current.generation, policy.version <= current.version {
                packetFlowMemoryLock.unlock()
                return rejected(.staleVersion, current: current)
            }
        }
        packetFlowMemoryPolicy = policy
        packetFlowMemoryLock.unlock()

        guard let bridge = currentPacketFlowBridge() else {
            return PacketFlowMemoryApplyResult(
                accepted: true,
                applied: false,
                reason: .storedForNextBridge,
                policyGeneration: policy.generation,
                policyVersion: policy.version,
                bridgeGeneration: 0,
                appliedPolicyGeneration: 0,
                appliedPolicyVersion: 0
            )
        }
        let result = bridge.applyMemoryPolicy(policy)
        if result.reason == .bridgeStopped {
            // The store accepted it for the next bridge; this stopped object did not.
            return PacketFlowMemoryApplyResult(
                accepted: true,
                applied: false,
                reason: .storedForNextBridge,
                policyGeneration: policy.generation,
                policyVersion: policy.version,
                bridgeGeneration: result.bridgeGeneration,
                appliedPolicyGeneration: result.appliedPolicyGeneration,
                appliedPolicyVersion: result.appliedPolicyVersion
            )
        }
        return result
    }

    func packetFlowMemorySnapshot() -> PacketFlowMemorySnapshot? {
        currentPacketFlowBridge()?.memoryControlSnapshot()
    }

    /// Revokes only the named owner generation. A retire from an older owner cannot clear its
    /// successor's policy. The live bridge is unfrozen/cleared as part of the same serial-queue
    /// state change; the generation remains retired, so a delayed offer for it is rejected.
    @discardableResult
    func retirePacketFlowMemoryGeneration(_ generation: UInt64) -> PacketFlowMemoryApplyResult {
        packetFlowMemoryLock.lock()
        let current = packetFlowMemoryPolicy
        let stale: Bool
        if generation == 0 {
            stale = true
        } else if let current {
            stale = generation != current.generation
        } else {
            stale = generation <= packetFlowMemoryRetiredGeneration
        }
        if stale {
            packetFlowMemoryLock.unlock()
            return PacketFlowMemoryApplyResult(
                accepted: false,
                applied: false,
                reason: .staleGeneration,
                policyGeneration: generation,
                policyVersion: current?.version ?? 0,
                bridgeGeneration: 0,
                appliedPolicyGeneration: current?.generation ?? 0,
                appliedPolicyVersion: current?.version ?? 0
            )
        }
        packetFlowMemoryRetiredGeneration = max(packetFlowMemoryRetiredGeneration, generation)
        packetFlowMemoryPolicy = nil
        packetFlowMemoryLock.unlock()
        let bridge = currentPacketFlowBridge()
        if let result = bridge?.retireMemoryPolicy(generation) {
            return result
        }
        return PacketFlowMemoryApplyResult(
            accepted: true,
            applied: false,
            reason: .retired,
            policyGeneration: generation,
            policyVersion: current?.version ?? 0,
            bridgeGeneration: 0,
            appliedPolicyGeneration: 0,
            appliedPolicyVersion: 0
        )
    }

    /// Runs `body` with the lifecycle lock held, and nothing else. Keeping this a function rather
    /// than a `defer` at the call site is what makes it visible that the takeover wait below is
    /// outside the protected region.
    private func withServiceLifecycleLock<T>(_ body: () throws -> T) rethrows -> T {
        serviceLifecycleLock.lock()
        defer { serviceLifecycleLock.unlock() }
        return try body()
    }

    #if os(iOS)
        private enum TunnelTakeoverResult {
            case applied
            case timedOut
            case superseded
        }

        /// Waits for the platform interface to install this attempt's network settings.
        ///
        /// The wait is outside `serviceLifecycleLock`: it can last three seconds, and a concurrent
        /// `stopService()` - reachable synchronously from the core's gRPC goroutine - must not sit
        /// behind it. The generation check is what keeps that safe: a stop (or a newer start) bumps
        /// the generation, this call returns `.superseded`, and the caller reports that instead of
        /// accepting a flag an older attempt set.
        private func waitForTunnelTakeover(generation: UInt64) async -> TunnelTakeoverResult {
            for _ in 0 ..< 30 {
                // Check the generation FIRST: if a stop landed after an old attempt applied its
                // settings, the stale success must not be accepted as this attempt's evidence.
                let isCurrent = generation == currentServiceGeneration()
                if !isCurrent {
                    return .superseded
                }
                if ExtensionPlatformInterface.didApplyTunnelNetworkSettings {
                    return .applied
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            let isCurrent = generation == currentServiceGeneration()
            if !isCurrent {
                return .superseded
            }
            return ExtensionPlatformInterface.didApplyTunnelNetworkSettings ? .applied : .timedOut
        }
    #endif

    /// Starts (or reloads) the service inside the running command server.
    ///
    /// # Why the server is a `guard` and not a force-unwrap
    ///
    /// This used to be `commandServer!.startOrReloadService(...)`, the only force-unwrap of that
    /// property in the file. It is reachable with `commandServer == nil`, on two paths that need no
    /// exotic timing:
    ///
    ///   * `stopTunnel` sets `commandServer = nil` (its own assignment inside the shutdown block, now
    ///     guarded by an identity check so it cannot nil a server a concurrent start installed), and
    ///     the guard above the call reads `tunnelOptions` - which `stopTunnel` never clears. A
    ///     `handleAppMessage` that arrives
    ///     during or after a stop therefore passes the guard and traps.
    ///   * `startTunnel` sets `tunnelOptions` (`:201`) before it creates the server (`:250`), so a
    ///     start that fails in between leaves exactly that state behind.
    ///
    /// A trap in the extension is not a caught error: it kills the provider process, which is the one
    /// outcome this whole file is arranged to avoid, and on the device it is indistinguishable from
    /// "the tunnel stopped working". The other two uses of `commandServer` in this function's family
    /// are folded in for the same reason.
    ///
    /// # Why the apply goes through the report entry
    ///
    /// `startOrReloadService` returns an error or nothing, and an interrupted or recovered apply
    /// returns NOTHING - so the extension could not tell "my document is running" from "the daemon
    /// recovered to another one". `applyServiceChangeReport` returns the report the call itself
    /// produced, which is what the receipt the app reads is built from. The error-only contract is
    /// kept in the kernel for every other embedder; this one no longer needs it.
    ///
    /// - Parameter reinstallsPlatformSettings: true when this apply is happening because the
    ///   platform's own settings changed. The document may be identical, so the core will satisfy
    ///   the request in place and never call `openTun`; the platform half must therefore be treated
    ///   as a NEW install and confirmed with the takeover check.
    /// - Parameter attemptStopToken: set when the caller stopped the service on purpose to
    ///   replace it. The stop token captured by that caller lets this attempt re-open the failure
    ///   gate's stopping latch only while no newer stop has arrived.
    private func startService(isReload: Bool = false,
                              reinstallsPlatformSettings: Bool = false,
                              requestID: String = "",
                              attemptStopToken: UInt64? = nil) async throws -> ApplyOutcomeDocument?
    {
        #if os(iOS)
            // No reload, settings reapply or rebuilt-generation path may continue after a fuse won.
            try abortIfMemoryFuseTerminal()
        #endif
        guard let configContent = tunnelOptions?["configContent"] as? String else {
            throw ExtensionStartupError("(packet-tunnel) error: missing configContent in tunnel options")
        }
        guard let commandServer else {
            // Not `ExtensionStartupError`: this is the ordinary "the server is gone" case, and the
            // caller's `handleAppMessage` catch turns it into a message for the app rather than a
            // process death. `reloadService` rethrows it, so `reasserting` is still restored by its
            // `defer`.
            throw ExtensionStartupError("(packet-tunnel) error: command server is not running")
        }

        #if os(iOS)
            // The local signing loopback address is injected into this run's in-memory
            // configuration, never into the profile file. Turning the switch off and reloading
            // therefore leaves the user's configuration exactly as they wrote it, and the core
            // only ever sees the address while the switch is on.
            let loopbackAddress: [String] = overridePreferences?.localSigningLoopback == true
                ? [Self.localSigningLoopbackAddress]
                : []
        #else
            let loopbackAddress: [String] = []
        #endif
        let options = OverrideOptions(
            autoRedirect: false,
            includePackage: [],
            excludePackage: [],
            loopbackAddress: loopbackAddress
        )
        #if os(iOS)
            // A new tunnel session must not inherit the previous session's success. A reload keeps
            // the running TUN and deliberately does not re-check - unless it is reinstalling the
            // platform's settings, which is exactly what the check exists to confirm.
            if !isReload || reinstallsPlatformSettings {
                tunnelTakeoverChecked = false
                ExtensionPlatformInterface.resetTunnelTakeoverCheck()
            }
        #endif
        // Held only across the apply and the generation bump. The takeover wait below is NOT in this
        // region: it can take three seconds, and `stopService()` (called from the core's gRPC
        // goroutine) must not block behind it. The generation makes that safe.
        var generation: UInt64 = 0
        var document: ApplyOutcomeDocument?
        // HK-P1-03-R2: the token is read before this attempt begins. A platform-settings rebuild
        // stops the old service and then starts a new one inside the SAME session, so the
        // session-wide stop latch must be re-opened for the rebuilt service - but only if no stop
        // is newer than this attempt (the token check below).
        let stopToken = attemptStopToken ?? tunnelFailureGate.currentStopToken()
        // HK-P1-03-R3: open the deferral window before the core can publish a replacement. The
        // window closes only after this attempt has adopted the generation that apply published -
        // or has ended without one - so a report that lands in between is judged against the new
        // generation instead of the number the rebuild replaced. Without this, the publish inside
        // the core and the platform's adoption of its number are two separate instants, and a
        // delayed report was allowed to cancel the tunnel in the gap between them.
        //
        // The window is a depth, not a flag: a second attempt can begin before this one has adopted
        // and closed (the lifecycle lock covers only the core call), and this attempt's close must
        // not end the window that attempt still owns.
        //
        // Open the window BEFORE the replacement latch: between the two calls a report must be
        // held, not judged. With the latch first, `beginReplacement()` clears `isStopping` and a
        // report arriving in the gap would see neither stopping nor applying and could cancel live.
        // Do not unilaterally unbind the memory-fuse reporter here. Go serializes Bind/Report and
        // tunnel publication under its change guard: a retained apply must still deliver an
        // already-claimed terminal event, while a real publish/stop sends bind(0) before a
        // successor can bind. Swift therefore follows Go's ordered bind callbacks instead of
        // dropping the terminal event before Go decides whether the old generation survives.
        tunnelFailureGate.beginApply()
        if let attemptStopToken {
            // The stop that preceded this attempt was ours: it exists to replace the service, not
            // to end the session, so the replacement's own first report must still be judged. The
            // token check makes a genuine stop that arrived after ours win instead.
            if !tunnelFailureGate.beginReplacement(ifStopTokenIs: attemptStopToken) {
                writeMessage("(packet-tunnel) a stop newer than this rebuild arrived; the failure takeover stays silent for this attempt", level: .debug)
            }
        }
        var failureApplyWindowIsOpen = true
        func closeFailureApplyWindow() {
            guard failureApplyWindowIsOpen else {
                return
            }
            failureApplyWindowIsOpen = false
            guard let held = tunnelFailureGate.finishApply() else {
                // Another attempt is still in flight and owns the window; its close judges the
                // reports held now, against the generation it adopts. The close and that judgement
                // are one locked step, so a new attempt cannot slip between them.
                return
            }
            for coreFailure in held.core {
                applyTunnelFailureDecision(coreFailure.decision, source: coreFailure.source, reason: coreFailure.reason)
            }
            for platformFailure in held.platform {
                applyTunnelFailureDecision(platformFailure.decision, source: platformFailure.source, reason: platformFailure.reason)
            }
        }
        defer { closeFailureApplyWindow() }
        #if os(iOS)
            // The replacement latch refuses once a fuse has won. Check it with the TUN apply
            // window's defer already installed: a fuse racing with the latch must not let this
            // apply reach the core or leave that unrelated window open on the thrown error.
            try abortIfMemoryFuseTerminal()
        #endif
        do {
            try withServiceLifecycleLock {
                generation = bumpServiceGeneration()
                // The request token reaches the kernel now. `applyServiceChangeReportWithRequest`
                // echoes it in `report.requestId` and names the instance it left running, which is
                // what the receipt carries back to the app. A kernel that predates the entry falls
                // back to the token-less call: refusing there would turn an old core into a
                // tunnel that cannot reload at all.
                let report: String
                if requestID.isEmpty {
                    report = commandServer.applyServiceChangeReport(configContent, options)
                } else {
                    report = commandServer.applyServiceChangeReportWithRequest(
                        requestID,
                        configContent,
                        options
                    )
                }
                document = ApplyOutcomeDocument.decode(report)
                #if os(iOS)
                    // Fuse may win while apply is executing. Do not adopt/report success or enter a
                    // later restart/poll path; the handler has already requested terminal cancellation.
                    try abortIfMemoryFuseTerminal()
                #endif
            }
        } catch let terminalError as NSError
            where terminalError.domain == MemoryFusePolicy.errorDomain && terminalError.code == MemoryFusePolicy.errorCode
        {
            // Preserve the fixed fuse error identity through the generic apply wrapper.
            throw terminalError
        } catch {
            throw ExtensionStartupError("(packet-tunnel) error: start service: \(error.localizedDescription)")
        }
        guard let document, let result = document.outcomeStatus else {
            // The bridge answered something this build cannot read. Treating that as success is the
            // one option that must not be taken: the app would show a configuration that nothing
            // confirmed. The (unreadable) document still travels with the failure so the receipt can
            // say what did arrive.
            throw ExtensionApplyFailure(
                message: "(packet-tunnel) the apply report could not be read",
                document: document
            )
        }
        if !requestID.isEmpty,
           let echoedRequestID = document.report?.requestID, !echoedRequestID.isEmpty,
           echoedRequestID != requestID
        {
            // The kernel named a different apply than the one this request asked for. That is not
            // this request's report, whatever its status says.
            throw ExtensionApplyFailure(
                message: "(packet-tunnel) the daemon answered apply request \(echoedRequestID), not \(requestID)",
                document: document
            )
        }
        if document.ok == false, result != .recovered {
            // `recovered` is not a failure: the daemon is running the stored last-good document, and
            // the tunnel works. Every other not-ok status means the requested document is not what
            // runs - and the document's `retained` says whether the previous one still serves.
            throw ExtensionApplyFailure(
                message: document.error ?? "(packet-tunnel) the configuration was not applied",
                document: document
            )
        }
        // HK-P1-03-R3: the libbox generation is authoritative for "the TUN was replaced". A live
        // reload (`unchanged`/`applied_live`) keeps the same number and the same one-report
        // entitlement; a started/restarted apply - and a recovery that rebuilt the TUN - publishes
        // the next number and resets the rule. Comparing the number also covers the case the
        // status enum does not spell out, without re-arming on every successful apply.
        let coreGeneration = commandServer.currentTunnelGeneration()
        let reloadReplacedTheTun = tunnelFailureGate.currentCoreGeneration() != coreGeneration
        #if os(iOS)
            // No TUN-failure takeover, rebuild success or final commit after the fuse has won.
            try abortIfMemoryFuseTerminal()
        #endif
        if reloadReplacedTheTun, generation == currentServiceGeneration() {
            if tunnelFailureGate.beginServiceRestart(ifStopTokenIs: stopToken, coreGeneration: coreGeneration) == nil {
                writeMessage("(packet-tunnel) a stop was requested before this start could re-arm the failure takeover; reports stay silent for this attempt", level: .debug)
            } else {
                writeMessage("(packet-tunnel) failure takeover re-armed for tunnel generation \(coreGeneration)", level: .info)
            }
        }
        // The generation is adopted (or the stop won): a report held during the apply can now be
        // judged against the number that is actually running.
        closeFailureApplyWindow()
        #if os(iOS)
            try abortIfMemoryFuseTerminal()
            // A tunnel that started but never asked the system to route through it is connected and
            // carries nothing, and nothing reports it: the NE session stays up, the start call
            // returned without error, and the app has no shared container from which to read this
            // process's log. The check costs at most three seconds on the first start and turns that
            // silent state into an error the system shows the user.
            if !tunnelTakeoverChecked {
                switch await waitForTunnelTakeover(generation: generation) {
                case .applied:
                    tunnelTakeoverChecked = true
                case .superseded:
                    throw ExtensionStartupError(
                        "(packet-tunnel) the start was superseded by a stop or another start while waiting for network settings"
                    )
                case .timedOut:
                    let hasTunInbound = configContent.contains("\"tun\"")
                    throw ExtensionStartupError(
                        "(packet-tunnel) the tunnel is connected but the core never took it over: no network settings were applied within 3s. "
                            + "config mentions a tun inbound: \(hasTunInbound); config bytes: \(configContent.utf8.count)"
                    )
                }
            }
            // The takeover wait yields for up to three seconds. A fuse accepted during it still
            // preempts appliedPlatformSettings publication and the successful return.
            try abortIfMemoryFuseTerminal()
        #endif
        #if os(macOS)
            if !Variant.useSystemExtension, commandServer.needWIFIState() {
                locationManager = CLLocationManager()
                locationDelegate = stubLocationDelegate()
                locationManager!.delegate = locationDelegate
                locationManager!.requestLocation()
            }
        #endif
        // What the system now has installed - and only when this apply is what installed it.
        //
        // A live apply (`unchanged`/`applied_live`) never reopened the TUN, so the settings the
        // caller asked for are NOT in the system yet. Recording them anyway would make the next
        // attempt on the same settings compare equal and never force the rebuild that is still
        // missing - a switch that quietly stops working after one failed rebuild.
        if let tunnelOptions, result.reinstalledTunnel {
            appliedPlatformSettings = platformSettings(tunnelOptions)
        }
        return document
    }

    #if os(macOS)

        class stubLocationDelegate: NSObject, CLLocationManagerDelegate {
            func locationManagerDidChangeAuthorization(_: CLLocationManager) {}

            func locationManager(_: CLLocationManager, didUpdateLocations _: [CLLocation]) {}

            func locationManager(_: CLLocationManager, didFailWithError _: Error) {}
        }

    #endif

    /// Stops the running service. Blocks until the exclusive region is free.
    ///
    /// This is the shape the core's own `serviceStop()` callback needs: it is not a teardown, and the
    /// core asking to stop is entitled to wait for a consistent stop. The tunnel-teardown entry point
    /// passes a bound to `performStopService` instead, because there the wait is the defect.
    @discardableResult
    func stopService() -> UInt64 {
        performStopService(waitingAtMost: nil)
    }

    /// Stops the running service from the tunnel teardown, without waiting indefinitely for an
    /// in-flight service change.
    ///
    /// # Why a bounded wait and not "just call it"
    ///
    /// `startService()` holds `serviceLifecycleLock` across `commandServer.applyServiceChangeReport()`
    /// - an unbounded core call that opens the TUN and waits for the platform's network settings. The
    /// system calls `stopTunnel` when the user asks for the tunnel to stop, and it gives the provider a
    /// limited window to return; waiting for that lock can outlast it, so `stopTunnel` never finishes
    /// and the teardown is left to the system's own patience. That is the second half of the
    /// "the VPN occupies the slot" report, and it survives the app-side fix on its own.
    ///
    /// # What is skipped when the lock is busy, and why that is safe
    ///
    /// The exclusive work is `closeService()` + `reset()`. Both are skipped, deliberately:
    ///
    ///   * `closeService()` asks the core to stop. `stopTunnel` closes the command server immediately
    ///     after this call returns, which tears the same thing down harder - and is what the code
    ///     would do anyway a hundred milliseconds later.
    ///   * `reset()` assigns `nwMonitor` from outside `pathMonitorQueue`. Doing that while a start is
    ///     inside `startDefaultInterfaceMonitor` is a data race on that property - the very race the
    ///     lock exists to prevent - so the teardown does not take it. It does the correctness-relevant
    ///     half, `retireInterfaceMonitor()`, which is queue-confined and stops an abandoned monitor
    ///     from ever publishing again.
    ///
    /// What is *not* skipped is the generation bump, and the order it happens in is load-bearing: it
    /// is bumped **before the lock is even attempted**. Bumping after the attempt would leave a doomed
    /// start un-invalidated for as long as this call waits - up to the whole bound - which is exactly
    /// the window the bound exists to shorten. The small generation lock is taken and released here
    /// without the lifecycle lock held, so the documented order (lifecycle -> generation) holds; the
    /// two are never nested in the other direction.
    @discardableResult
    private func performStopService(waitingAtMost timeout: TimeInterval?) -> UInt64 {
        // An active stop is silent by contract (HK-P1-03). Marking it first is what makes a
        // failure report that races the stop a no-op; without it a report already inside the
        // provider would cancel a tunnel the user is deliberately closing.
        //
        // The token is returned, not re-read later: a caller that read the gate's current token
        // after this call returned would adopt a stop that arrived in between as its own.
        let stopToken = tunnelFailureGate.beginStop()
        _ = bumpServiceGeneration()

        var acquired: Bool
        if let timeout {
            acquired = serviceLifecycleLock.lock(before: Date().addingTimeInterval(timeout))
        } else {
            serviceLifecycleLock.lock()
            acquired = true
        }
        guard acquired else {
            platformInterface.retireInterfaceMonitor()
            writeMessage("(packet-tunnel) stop service: a service change is still in flight; the teardown proceeded without the exclusive stop")
            // The core's own close is skipped above, so the pump must not be left running: the
            // bridge's peer end would stay open with nobody consuming it.
            stopPacketFlowBridge()
            return stopToken
        }
        defer { serviceLifecycleLock.unlock() }
        do {
            try commandServer?.closeService()
        } catch {
            writeMessage("(packet-tunnel) stop service: \(error.localizedDescription)")
        }
        // Order is load-bearing: the core closes its device (and therefore its end of the
        // socketpair) first, and the platform pump second. The reverse order makes a normal stop
        // look like a transport failure to the Go bridge.
        stopPacketFlowBridge()
        platformInterface.reset()
        return stopToken
    }

    /// Restarts the service inside the same command server.
    ///
    /// This is deliberately not a place the screen-state observer is touched. A reload replaces the
    /// running config, not the process or the command server, and re-registering the notifications
    /// here would leave the previous tokens behind and hand the core a second, independent device
    /// axis. The observer outlives a reload by construction - see `startScreenStateObserver` and
    /// `stopScreenStateObserver`, which are the only two call sites and are both in the tunnel
    /// lifecycle.
    func reloadService() async throws {
        writeMessage("(packet-tunnel) reloading service")
        reasserting = true
        defer {
            reasserting = false
        }
        _ = try await startService(isReload: true)
    }

    /// Reloads the currently selected remote profile with a body the extension's own profile
    /// updater fetched. The profile identity is checked against the start options the tunnel was
    /// created with so a stale refresh can never replace another profile's document.
    func reloadService(configContent: String, profileID: Int64, isCurrent: @escaping () -> Bool) async throws {
        guard isCurrent(), var options = tunnelOptions, (options["profileID"] as? NSNumber)?.int64Value == profileID else {
            throw CancellationError()
        }
        options["configContent"] = NSString(string: configContent)
        try persistStartOptions(options)
        tunnelOptions = options
        try await reloadService()
    }

    /// How long the tunnel teardown waits for an in-flight service change before proceeding without it.
    ///
    /// Short on purpose: it only has to cover the ordinary case where the lock is free or released
    /// almost immediately. Its job is to bound the wait, not to give a wedged apply more time.
    private static let teardownLockTimeout: TimeInterval = 2

    override open func stopTunnel(with reason: NEProviderStopReason) async {
        #if os(iOS)
            // Capture both identities atomically at entry, before any suspension. Teardown below
            // may outlive this session; it must never read and clear a newer session's record.
            let memoryFuseStopClaim: MemoryFuseStopClaim?
            if MemoryFusePolicy.consumerIntegrationEnabled, let reporter = memoryFuseReporter {
                memoryFuseStopClaim = memoryFuseGate.beginStop(session: reporter.session)
            } else {
                memoryFuseStopClaim = nil
            }
            memoryFuseReporter = nil
            // Confirm an unfused explicit user stop from this identity-matched entry claim before
            // any suspension. The long teardown cannot leave an armed record that a status observer
            // mistakes for a crash, and a later session B is protected by its different ID.
            if reason == .userInitiated, let memoryFuseStopClaim, !memoryFuseStopClaim.fuseWon,
               let memoryFuseSessionID = memoryFuseStopClaim.protectionSessionID
            {
                _ = memoryFuseProtection.confirmConfirmedNormalStop(sessionID: memoryFuseSessionID)
            }
        #endif
        writeMessage("(packet-tunnel) stopping, reason: \(reason)")
        #if os(iOS)
            // Before the command server, and before `stopService()`. The observer publishes into
            // the server through a weak reference, and `cancel()` fences the callbacks
            // synchronously, so nothing can reach the core once this returns.
            stopScreenStateObserver()
        #endif
        #if os(iOS) || os(tvOS)
            profileUpdater?.cancel()
            profileUpdater = nil
        #endif
        // Bounded: `stopTunnel` has to return. See `performStopService`.
        performStopService(waitingAtMost: Self.teardownLockTimeout)
        // # Why this identity check is load-bearing
        //
        // `if let server = commandServer` captures the CURRENT server, and the `Task.sleep` below is a
        // suspension point: the extension's actor can run another task during it. If a new
        // `startTunnel` completes in that window it creates and starts a NEW command server and
        // assigns it to this same property - and the unconditional `commandServer = nil` that used to
        // be here would then have (a) closed the new, healthy server and (b) dropped the only
        // reference to it. The tunnel would be running with a closed command server, so the app's
        // channel to it dies, `reloadService` starts failing, and a later `stopTunnel` would find
        // `commandServer == nil` and skip the cleanup entirely - leaking whatever the new start built.
        //
        // The same reasoning applies to the macOS block below: `xpcListener.invalidate()`,
        // `xpcService = nil` and the command-server release are all "tear down the surface I owned", so they
        // are conditional on the server being the one this call captured. The earlier comment here
        // claimed this ordering was safe for macOS *because* the stop runs first; that is only true
        // when nothing started in between, which is exactly what cannot be assumed.
        if let server = commandServer {
            try? await Task.sleep(nanoseconds: 100 * NSEC_PER_MSEC)
            let serverIsStillCurrent = commandServer === server
            server.close()
            if serverIsStillCurrent {
                commandServer = nil
                #if os(macOS)
                    if Variant.useSystemExtension {
                        xpcService.markServiceNotReady(NSError(domain: "CommandXPC", code: -1, userInfo: [
                            NSLocalizedDescriptionKey: "Command server stopped",
                        ]))
                        xpcListener.invalidate()
                        xpcListener = nil
                        xpcService.commandServer = nil
                        xpcService = nil
                    }
                #endif
            } else {
                Self.logger.info("stopTunnel: a new command server was installed during the stop; releasing the previous one only")
            }
        }
        #if os(macOS)
            locationManager = nil
            locationDelegate = nil
        #endif
        #if os(iOS)
            if #available(iOS 18.0, *) {
                ControlCenter.shared.reloadControls(ofKind: ExtensionProfile.controlKind)
            }
            // Only the identity-matched memory claim is released here. Durable normal-stop
            // confirmation happened atomically at entry for an unfused explicit user stop; a fuse
            // winner or any other end remains protected.
            if MemoryFusePolicy.consumerIntegrationEnabled, let memoryFuseStopClaim {
                _ = memoryFuseGate.finishStop(memoryFuseStopClaim)
            }
        #endif
    }

    #if os(iOS)
        private func abortIfMemoryFuseTerminal() throws {
            guard MemoryFusePolicy.consumerIntegrationEnabled, let memoryFuseReporter,
                  memoryFuseGate.isFused(session: memoryFuseReporter.session)
            else { return }
            throw MemoryFusePolicy.terminalError()
        }

        /// Unified generation contract with r227: the bridge calls this through the generated
        /// BindIOSMemoryFuseGeneration callback with the single generation snapshotted by the Go
        /// wrapper before new OOM Service sampling. Zero unbinds during replacement. Swift never
        /// compares this with the separate TUN-failure currentTunnelGeneration counter and never
        /// learns an expected number from the first report.
        private func handleMemoryFuseBinding(session: UInt64, generation: Int64) {
            guard MemoryFusePolicy.consumerIntegrationEnabled else { return }
            _ = memoryFuseGate.bindExpectedGeneration(session: session, generation: generation)
        }

        /// Independent optional memory-fuse terminal path. The gate atomically captures session,
        /// protection ID and cancel decision. Persistence gets one bounded 50 ms attempt so the
        /// normal path records the cause before cancel; all retry and notification-ledger work is
        /// dispatched to a private serial queue, so this synchronous Go callback never waits on it.
        private func handleMemoryFuseReport(session: UInt64, generation: Int64, footprintBytes: UInt64) -> Bool {
            guard MemoryFusePolicy.consumerIntegrationEnabled else { return false }
            if let claim = memoryFuseGate.claimTerminal(
                session: session,
                generation: generation,
                footprintBytes: footprintBytes
            ) {
                let error = MemoryFusePolicy.terminalError()
                // Persist the fuse cause BEFORE cancelling the tunnel. The status observer may
                // wake the App immediately on disconnect; an armed record without terminal
                // metadata would be misclassified as an unconfirmed abnormal exit.
                var terminalEventID: String?
                if let memoryFuseSessionID = claim.protectionSessionID {
                    terminalEventID = memoryFuseProtection.recordTerminalFuse(
                        sessionID: memoryFuseSessionID,
                        generation: claim.generation,
                        footprintBytes: claim.footprintBytes
                    )
                    if terminalEventID == nil {
                        Self.logger.error("memory-fuse terminal metadata could not be persisted; fail-closed protection remains armed")
                        // The synchronous attempt is bounded (50 ms total including the
                        // local lock). Never hold cancelTunnelWithError behind retries or
                        // any notice-ledger lock: the off-callback queue retries persistence
                        // and then submits/upgrades the same session-stable notice.
                        Self.enqueueMemoryFuseRetry(
                            store: memoryFuseProtection,
                            sessionID: memoryFuseSessionID,
                            generation: claim.generation,
                            footprintBytes: claim.footprintBytes
                        )
                    }
                }
                if claim.cancelEstablishedTunnel {
                    cancelTunnelWithError(error)
                }
                // Silence the unrelated TUN path and prevent late start-success publication.
                _ = tunnelFailureGate.beginStop()
                if terminalEventID != nil, let memoryFuseSessionID = claim.protectionSessionID {
                    Self.memoryFuseNoticeQueue.async {
                        Self.scheduleMemoryFuseSystemNotice(
                            sessionID: memoryFuseSessionID, footprintBytes: claim.footprintBytes
                        )
                    }
                }
                return true
            }
            // Go may retry its one retained event after rebinding the same published tunnel. The
            // original claim already scheduled cancel/metadata; acknowledge only that exact event.
            return memoryFuseGate.acknowledgesTerminal(
                session: session,
                generation: generation,
                footprintBytes: footprintBytes
            )
        }

        /// Off-callback retry when the first bounded terminal write lost the lock race.
        /// Multiple bounded attempts are safe: recordTerminalFuse is idempotent only while
        /// the same session's terminal marker is absent, and the notice is keyed by session.
        private static func enqueueMemoryFuseRetry(
            store: MemoryFuseProtectionStore,
            sessionID: String,
            generation: Int64,
            footprintBytes: UInt64
        ) {
            memoryFuseNoticeQueue.async {
                for attempt in 1 ... 8 {
                    if store.recordTerminalFuse(
                        sessionID: sessionID, generation: generation, footprintBytes: footprintBytes
                    ) != nil {
                        scheduleMemoryFuseSystemNotice(sessionID: sessionID, footprintBytes: footprintBytes)
                        return
                    }
                    Thread.sleep(forTimeInterval: 0.05 * Double(attempt))
                }
                Self.logger.error("memory-fuse terminal metadata retry exhausted; armed protection remains fail-closed and notice delivery continues")
                // The gate already accepted a real fuse and gave us its session ID/footprint.
                // Deliver the confirmed safety notice even when the metadata retry failed;
                // the armed durable record still blocks unprotected starts fail-closed.
                scheduleMemoryFuseSystemNotice(sessionID: sessionID, footprintBytes: footprintBytes)
            }
        }

        /// Submit or upgrade the optional system notice from the still-running extension.
        /// This runs on the private queue, never in Go's synchronous terminal callback. The
        /// shared opt-in and session-stable cross-process ledger identity allow an earlier
        /// unconfirmed notice for this session to be upgraded to the confirmed fuse reason.
        private static func scheduleMemoryFuseSystemNotice(sessionID: String, footprintBytes: UInt64) {
            guard MemoryFuseNotificationOptInStore().read().allowsExtensionNotice else { return }
            let ledger = MemoryFuseNoticeLedger(directory: FilePath.sharedDirectory)
            let eventID = MemoryFuseSystemNoticeText.notificationKey(sessionID: sessionID)
            guard let previousStrength = ledger.reserve(eventID, strength: 2) else { return }
            let content = UNMutableNotificationContent()
            content.title = MemoryFuseSystemNoticeText.fuseTitle
            content.body = MemoryFuseSystemNoticeText.fuseBody(footprintBytes: footprintBytes)
            content.sound = .default
            content.userInfo = ["memoryFuseEventID": eventID]
            let request = UNNotificationRequest(
                identifier: "memory-fuse-\(eventID)",
                content: content,
                trigger: nil
            )
            UNUserNotificationCenter.current().add(request) { error in
                if let error {
                    // A rejected submission must not poison the dedupe ledger. Release the
                    // reservation so a later App/extension reconciliation can try again.
                    _ = ledger.rollback(eventID, strength: 2, previousStrength: previousStrength)
                    Self.logger.error("memory-fuse immediate notice submission failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    #endif

    /// The app's apply channel: decode the request, decide whether the platform half changed, apply,
    /// and answer with a receipt.
    ///
    /// # Why the answer is never nil
    ///
    /// `sendProviderMessage` calls its handler with nil when the message could not be delivered, so
    /// an extension that answers nil on SUCCESS makes "applied", "crashed" and "never arrived" one
    /// value to the app. Every exit from here - including a failure - answers with the envelope
    /// `ExtensionApplyReceiptParser` decodes.
    ///
    /// # Why the platform settings are compared here
    ///
    /// A switch that only moves the platform's own settings (the APNs exclusion, the default-route
    /// exclusion, `include_all_networks`) leaves the profile document byte-identical. The core then
    /// answers "already runs this document" - truthfully, for the document - and may satisfy the
    /// reload by refreshing a provider in place, so `openTun` is never called and the new routes are
    /// never installed. The change is invisible to every comparison the kernel can make, so it is
    /// made here, where the settings live.
    override open func handleAppMessage(_ messageData: Data) async -> Data? {
        #if os(iOS) || os(tvOS)
            profileUpdater?.cancel()
            defer {
                profileUpdater?.check()
            }
        #endif
        // The app's session query. It is JSON, not the start-options plist, so it is answered
        // before the plist decode - a request with no configuration would otherwise be reported as
        // a malformed apply. Nothing is staged and nothing changes: the answer is this process's
        // tunnel identity, which lets a reload name the session it addresses.
        if let object = try? JSONSerialization.jsonObject(with: messageData) as? [String: Any],
           object[TunnelSessionIdentityMessage.operationKey] as? String == TunnelSessionIdentityMessage.operationValue
        {
            return try? JSONEncoder().encode([TunnelSessionIdentityMessage.sessionIDKey: tunnelSessionID])
        }
        let options: [String: NSObject]
        do {
            // HK-P2-03: a reload request may carry the Debug acceptance keys too; they are
            // session-start tools and must not reach memory, persistence, or a later start.
            options = ExtensionStartOptions.withoutDebugOptions(try ExtensionStartOptions.decode(messageData))
        } catch {
            return encodeReceipt(
                requestID: "",
                profileID: nil,
                bodyRevision: nil,
                ok: false,
                status: ExtensionApplyStatus.failed.rawValue,
                targetRevision: nil,
                activeRevision: nil,
                retained: nil,
                restartRequired: nil,
                persistence: nil,
                reason: "(packet-tunnel) the request could not be decoded: \(error.localizedDescription)"
            )
        }
        let requestID = options["requestID"] as? String ?? ""
        let profileID = (options["profileID"] as? NSNumber)?.int64Value
        let bodyRevision = options["bodyRevision"] as? String
        // The tunnel session the request declares, checked on the RECEIVING side before anything is
        // staged. A reload built for session A that arrives after session B started would otherwise
        // be applied by B, and the app would read B's success as A's.
        if case let .refuse(reason) = ExtensionSessionBinding.admission(
            expectedSessionID: options["expectedSessionID"] as? String,
            currentSessionID: tunnelSessionID
        ) {
            return encodeReceipt(
                requestID: requestID,
                profileID: profileID,
                bodyRevision: bodyRevision,
                ok: false,
                status: ExtensionApplyStatus.failed.rawValue,
                targetRevision: nil,
                activeRevision: nil,
                retained: nil,
                restartRequired: nil,
                persistence: nil,
                reason: "(packet-tunnel) \(reason)"
            )
        }
        guard let configContent = options["configContent"] as? String else {
            return encodeReceipt(
                requestID: requestID,
                profileID: profileID,
                bodyRevision: bodyRevision,
                ok: false,
                status: ExtensionApplyStatus.failed.rawValue,
                targetRevision: nil,
                activeRevision: nil,
                retained: nil,
                restartRequired: nil,
                persistence: nil,
                reason: "(packet-tunnel) the request carries no configuration"
            )
        }

        // The selection the request was built for, checked on the RECEIVING side before anything is
        // staged.
        //
        // The app compares "is this still the selected profile" immediately before it sends, and that
        // comparison cannot cover the gap between the send and this handler: a switch to B landing in
        // between leaves this request applying A's body to a session whose user has already left A.
        // The rule itself is pure and unit-tested (`ApplyRequestAdmission`); this is where it is
        // applied, i.e. before any side effect.
        let selectedProfileID = await SharedPreferences.selectedProfileID.get()
        if case let .refuse(reason) = ApplyRequestAdmission.decision(
            requestProfileID: profileID,
            selectedProfileID: selectedProfileID
        ) {
            return encodeReceipt(
                requestID: requestID,
                profileID: profileID,
                bodyRevision: bodyRevision,
                ok: false,
                status: ExtensionApplyStatus.failed.rawValue,
                targetRevision: nil,
                activeRevision: nil,
                retained: nil,
                restartRequired: nil,
                persistence: nil,
                reason: "(packet-tunnel) \(reason)"
            )
        }

        let candidate = platformSettings(options)
        let platformChange = PlatformSettingsPolicy.change(from: appliedPlatformSettings, to: candidate)
        var mayNeedPlatformRebuild = false
        // The candidate is only COMMITTED to the extension's memory when the apply succeeds.
        //
        // `applyStartOptions` overwrites `tunnelOptions` and `overridePreferences`, and those two are
        // what an option-less `reloadService()` and a later On-Demand start read. Writing them before
        // the core has looked at the candidate means a rejected document becomes the input for the
        // next reload: the disk still holds the previous record, the tunnel still runs the previous
        // document, and the extension answers the next reload from the candidate nobody accepted.
        //
        // The snapshot plus this flag is the smallest shape that covers every exit: each failure path
        // returns a receipt, and the restore runs on the way out. Success sets `committedOptions`,
        // which disarms the restore.
        let previousTunnelOptions = tunnelOptions
        let previousOverridePreferences = overridePreferences
        let previousLocale = previousTunnelOptions?["locale"] as? String
        var committedOptions = false
        defer {
            if !committedOptions {
                tunnelOptions = previousTunnelOptions
                overridePreferences = previousOverridePreferences
                // The locale is a third piece of state the candidate can change: `applyStartOptions`
                // pushes it into the kernel. Restoring the two stored values without it would leave a
                // rejected candidate's language in effect until the next accepted apply.
                try? ApplicationLocale.apply(previousLocale)
            }
        }
        switch platformChange {
        case .unchanged:
            break
        case .proxyOnly:
            // The platform can re-apply the proxy to the installed settings; the document apply
            // below still happens, because the profile itself may have changed too.
            writeMessage("(packet-tunnel) the system proxy switch changed; it is applied to the installed settings", level: .info)
            do {
                try platformInterface.setSystemProxyEnabled(candidate.systemProxyEnabled)
            } catch {
                // A system refusal is not a detail to swallow: the switch the user moved did not
                // reach the system, and reporting the document apply as success would hide it. The
                // platform undoes its own record first, so retrying the same value tries again.
                return encodeReceipt(
                    requestID: requestID,
                    profileID: profileID,
                    bodyRevision: bodyRevision,
                    ok: false,
                    status: ExtensionApplyStatus.failed.rawValue,
                    targetRevision: nil,
                    activeRevision: nil,
                    retained: nil,
                    restartRequired: nil,
                    persistence: nil,
                    reason: "(packet-tunnel) the system proxy switch could not be applied: \(error.localizedDescription)"
                )
            }
        case let .needsRebuild(keys):
            // Decision only; whether a rebuild is actually needed is known after the apply below.
            mayNeedPlatformRebuild = true
            writeMessage(
                "(packet-tunnel) the platform settings changed (\(keys.joined(separator: ", ")))",
                level: .info
            )
        }

        do {
            try applyStartOptions(options)
        } catch {
            return encodeReceipt(
                requestID: requestID,
                profileID: profileID,
                bodyRevision: bodyRevision,
                ok: false,
                status: ExtensionApplyStatus.failed.rawValue,
                targetRevision: nil,
                activeRevision: nil,
                retained: nil,
                restartRequired: nil,
                persistence: nil,
                reason: "(packet-tunnel) the request could not be applied: \(error.localizedDescription)"
            )
        }
        // The start record is written AFTER the apply succeeds, never before it. Writing it first
        // means a candidate the daemon refused is still the document `On-Demand` starts from, while
        // the tunnel runs the previous one - the record and reality disagree, and the disagreement
        // only surfaces on the next start.
        var startRecordPersistence: String?

        do {
            // # Why the apply comes FIRST, and the forced rebuild only after it
            //
            // A settings-only change leaves the document byte-identical, so the core answers
            // "already runs this document" and satisfies the reload in place - it never reopens the
            // TUN, and the new routes and exclusions are never installed. That is the case a
            // rebuild exists for.
            //
            // But a rebuild is not always needed: when the DOCUMENT also changed, the core rebuilds
            // the Box itself and calls `openTun` again, which reads the overrides this request has
            // already installed - so the system has the new settings without anything forced here.
            // The daemon's answer says which happened (`started`/`restarted` reopened the TUN;
            // `unchanged`/`applied_live` did not), and only the second case needs the close.
            //
            // Ordering it this way also removes the blind window the first version had: a candidate
            // the core cannot parse is refused BEFORE the running Box is touched, so a bad document
            // can no longer cost the tunnel by closing it first.
            var document = try await startService(isReload: true, requestID: requestID)
            // Only the two LIVE statuses need a forced rebuild: they are the ones where the daemon
            // satisfied the request without reopening the TUN. `recovered`, `interrupted` and
            // `failed` never reach here - `startService` throws for them (except `recovered`, whose
            // document is the last-good one and must not be closed again).
            if mayNeedPlatformRebuild, let applied = document?.outcomeStatus,
               applied == .unchanged || applied == .appliedLive
            {
                writeMessage(
                    "(packet-tunnel) the daemon applied the document without reopening the tunnel; rebuilding so the system installs the new settings",
                    level: .info
                )
                document = try await performApply(reinstallsPlatformSettings: true, requestID: requestID)
            }
            // The candidate is what runs now, so the record may name it. A refused write does not
            // fail the apply - the tunnel is running - but it is reported as `degraded`, because the
            // next On-Demand start will read the PREVIOUS record.
            do {
                try persistStartOptions(options)
            } catch {
                startRecordPersistence = "degraded"
                writeMessage(
                    "(packet-tunnel) the applied start options could not be saved; the next On-Demand start will use the previous record: \(error.localizedDescription)",
                    level: .error
                )
            }
            // The candidate is now the running document: memory and disk agree from here on.
            committedOptions = true
            return encodeReceipt(
                requestID: requestID,
                profileID: profileID,
                bodyRevision: bodyRevision,
                instanceID: document?.report?.instanceID,
                ok: document?.ok ?? false,
                status: document?.status ?? ExtensionApplyStatus.failed.rawValue,
                targetRevision: document?.report?.plan?.targetRevision,
                activeRevision: document?.report?.activeRevision,
                retained: document?.report?.retained,
                restartRequired: document?.report?.restartRequired,
                persistence: startRecordPersistence ?? document?.report?.persistence,
                reason: document?.report?.reason ?? document?.error
            )
        } catch let failure as ExtensionApplyFailure {
            // The daemon answered, and its answer is a failure. The receipt keeps the daemon's own
            // fields - `retained` above all - because "the previous document is still serving" and
            // "nothing is running" are different outcomes for the user, and only the document says
            // which one this is.
            return encodeReceipt(
                requestID: requestID,
                profileID: profileID,
                bodyRevision: bodyRevision,
                ok: false,
                status: failure.document?.status ?? ExtensionApplyStatus.failed.rawValue,
                targetRevision: failure.document?.report?.plan?.targetRevision,
                activeRevision: failure.document?.report?.activeRevision,
                retained: failure.document?.report?.retained,
                restartRequired: failure.document?.report?.restartRequired,
                persistence: failure.document?.report?.persistence,
                reason: failure.document?.report?.reason ?? failure.message
            )
        } catch {
            // Nothing reached a decision: the request could not be decoded, carried no configuration,
            // or the command server was gone. `retained` is deliberately nil - nobody established
            // whether a tunnel is running, so the app must not be told it stopped.
            return encodeReceipt(
                requestID: requestID,
                profileID: profileID,
                bodyRevision: bodyRevision,
                ok: false,
                status: ExtensionApplyStatus.failed.rawValue,
                targetRevision: nil,
                activeRevision: nil,
                retained: nil,
                restartRequired: nil,
                persistence: nil,
                reason: error.localizedDescription
            )
        }
    }

    /// One apply attempt, holding `reasserting` across a rebuild.
    ///
    /// `defer` runs at the end of its enclosing SCOPE, so the flag is set and cleared in a function
    /// of its own: inside the `if` it would be cleared the moment the close returned, which is
    /// exactly the gap the app draws as "the tunnel came back" while nothing is running.
    private func performApply(reinstallsPlatformSettings: Bool, requestID: String = "") async throws -> ApplyOutcomeDocument? {
        reasserting = reinstallsPlatformSettings
        defer {
            reasserting = false
        }
        let replacementStopToken: UInt64?
        if reinstallsPlatformSettings {
            writeMessage("(packet-tunnel) reloading service (rebuild)", level: .info)
            // Close first: the core's own restart path would also close the old Box, but the
            // document is IDENTICAL here, so it would take the live path instead and never ask the
            // platform to open a TUN. Closing is what makes the next apply a fresh start.
            //
            // The close is ours, not the user's: the start attempt below re-opens the gate's stop
            // latch and re-arms adoption for the replacement, and only while this token is still
            // the newest one. It is the token `beginStop()` returned, not one read afterwards: a
            // genuine stop that arrived between the two would otherwise be adopted as ours.
            replacementStopToken = stopService()
        } else {
            replacementStopToken = nil
        }
        return try await startService(
            isReload: !reinstallsPlatformSettings,
            reinstallsPlatformSettings: reinstallsPlatformSettings,
            requestID: requestID,
            attemptStopToken: replacementStopToken
        )
    }

    /// One apply attempt that reached the daemon and did not end with the requested document running.
    ///
    /// It carries the daemon's own outcome document, because the receipt the app reads has to keep
    /// `retained`, the revisions and the persistence state even when the attempt failed. Throwing a
    /// plain error string here is what made "the previous document is still serving" arrive at the
    /// app as "nothing is running".
    struct ExtensionApplyFailure: LocalizedError {
        let message: String
        let document: ApplyOutcomeDocument?

        var errorDescription: String? {
            message
        }
    }

    /// The platform settings an apply would install, as one comparable value.
    ///
    /// Both halves are here because both reach the system: the protocol configuration is what iOS
    /// routes on, and the start options carry the platform's own route and proxy decisions.
    private func platformSettings(_ options: [String: NSObject]) -> PlatformSettingsSnapshot {
        var snapshot = PlatformSettingsSnapshot(
            systemProxyEnabled: (options["systemProxyEnabled"] as? NSNumber)?.boolValue ?? true,
            excludeDefaultRoute: (options["excludeDefaultRoute"] as? NSNumber)?.boolValue ?? false,
            autoRouteUseSubRangesByDefault: (options["autoRouteUseSubRangesByDefault"] as? NSNumber)?.boolValue ?? false,
            excludeAPNsRoute: (options["excludeAPNsRoute"] as? NSNumber)?.boolValue ?? false,
            localSigningLoopback: (options["localSigningLoopback"] as? NSNumber)?.boolValue ?? false
        )
        #if !os(tvOS)
            snapshot.includeAllNetworks = protocolConfiguration.includeAllNetworks
            snapshot.excludeLocalNetworks = protocolConfiguration.excludeLocalNetworks
            snapshot.enforceRoutes = protocolConfiguration.enforceRoutes
            if #available(iOS 16.4, macOS 13.3, *) {
                snapshot.excludeAPNs = protocolConfiguration.excludeAPNs
                snapshot.excludeCellularServices = protocolConfiguration.excludeCellularServices
            }
            if #available(iOS 17.4, macOS 14.4, *) {
                snapshot.excludeDeviceCommunication = protocolConfiguration.excludeDeviceCommunication
            }
        #endif
        return snapshot
    }

    /// Encodes one receipt. It is the ONLY shape this extension answers with, so the app has one
    /// decoder and one set of rules.
    private func encodeReceipt(
        requestID: String,
        profileID: Int64?,
        bodyRevision: String?,
        instanceID: String? = nil,
        ok: Bool,
        status: String,
        targetRevision: String?,
        activeRevision: String?,
        retained: Bool?,
        restartRequired: Bool?,
        persistence: String?,
        reason: String?
    ) -> Data? {
        let message = ExtensionApplyReceiptMessage(
            requestID: requestID,
            sessionID: tunnelSessionID,
            profileID: profileID,
            bodyRevision: bodyRevision,
            instanceID: instanceID,
            ok: ok,
            status: status,
            targetRevision: targetRevision,
            activeRevision: activeRevision,
            retained: retained,
            restartRequired: restartRequired,
            persistence: persistence,
            reason: reason
        )
        do {
            return try JSONEncoder().encode(message)
        } catch {
            Self.logger.error("encode apply receipt: \(error.localizedDescription)")
            return nil
        }
    }

    /// The process is going to sleep.
    ///
    /// `pause()` publishes the sleep EDGE and then the LEVEL: on iOS the level is entered once and
    /// lifted by an unlock, so a level-only pause would leave the next sleep unmeasured.
    override open func sleep() async {
        if let commandServer {
            commandServer.pause()
        }
    }

    /// The process ran again.
    ///
    /// `wake()` is an EDGE only on iOS - the platform resumes the extension for every push and
    /// background task, and letting a resume lift the device pause would release health checks,
    /// probes and statistics for a phone in a pocket.
    ///
    /// A resume is also the one moment the process knows it was suspended, and Darwin notifications
    /// are not delivered to a suspended process: a lock or an unlock that happened while the
    /// extension was away was never delivered. `resync()` re-reads both names once so that lock is
    /// not lost, and the two reads are the evidence for the other direction too: a `0` that follows
    /// this observer's own confirmed `1` publishes the unlock nobody delivered, as an EDGE, because
    /// the pair of reads is the transition and only `lifecycle.woke()` releases the pause. It is not
    /// a poll, nothing schedules it, and an initial or unknown `0` still publishes nothing - so a
    /// device this observer never saw locked cannot be woken from here.
    override open func wake() {
        if let commandServer {
            commandServer.wake()
        }
        #if os(iOS)
            screenStateObserver?.resync()
        #endif
        #if os(iOS) || os(tvOS)
            profileUpdater?.check()
        #endif
    }
}

/// libbox's tunnel-failure reporter, wired to one provider session (HK-P1-03).
///
/// libbox calls `reportTunFailure` on the goroutine that observed the engine exit, at most once
/// per tunnel generation. The session and the generation captured here are the platform's half of
/// that rule: a report that arrives after this session stopped, after a newer session began, or
/// for a TUN a rebuild replaced must not reach `cancelTunnelWithError`. The provider decides that;
/// this object only carries the numbers libbox gives it.
private final class TunFailureReporter: TunFailureGenerationReporter, @unchecked Sendable {
    private weak var provider: ExtensionProvider?
    private let session: UInt64

    init(provider: ExtensionProvider, session: UInt64) {
        self.provider = provider
        self.session = session
    }

    func reportTunFailure(_ generation: Int64, _ reason: String) {
        let reason = reason.isEmpty ? String(localized: "the core reported a tunnel failure without a reason") : reason
        provider?.handleTunnelFailure(
            session: session,
            generation: generation,
            source: String(localized: "core"),
            reason: reason
        )
    }
}

#if os(iOS)
    /// REV5 libbox `IOSMemoryFuseReporter` generated protocol has the lowercase requirements
    /// `bindIOSMemoryFuseGeneration(_:)` and `reportIOSMemoryFuse(_:_:) -> Bool` acknowledgment.
    /// The class provides both with the exact Int64/UInt64 boundary; registration stays gated.
    extension MemoryFuseReporter: IOSMemoryFuseReporter {}
#endif
