import Darwin
import Foundation
import NetworkExtension
import os

/// The PacketFlow fallback transport for the tunnel (HK-P1-04).
///
/// # Why a fallback exists at all
///
/// On Apple platforms the core normally reads a utun control socket directly: the provider asks
/// NetworkExtension for the descriptor and hands it over, and the Go stack does its own I/O. That
/// is the fast path and it stays the first choice. But a NetworkExtension is not guaranteed to
/// expose that descriptor: the private `socket.fileDescriptor` key can be absent from a build or
/// a platform version, and `getTunnelFileDescriptor()`'s scan can come up empty. Until this
/// class existed, both probes failing was terminal ("Missing file descriptor") and the tunnel
/// could not start in exactly the configuration the fallback was designed for.
///
/// The fallback is the transport Hako already shipped and the Go side now classifies: an
/// `AF_UNIX`/`SOCK_DGRAM` socketpair. The core receives one end and runs the stack on a MemoryTun
/// (`tun.NewTunPacketFlow` + `tun.NewPacketFlowBridge`); this class keeps the other end and pumps
/// packets between it and `NEPacketTunnelFlow`.
///
/// # Wire format
///
/// Every datagram is `4-byte big-endian protocol family + one IP packet` - see
/// `PacketFlowFrame`. Uplink (system -> core): `packetFlow.readPackets` delivers raw packets plus
/// the family array, this class frames each one and sends it. Downlink (core -> system): a read
/// source on the socketpair drains frames, splits the header off and calls
/// `packetFlow.writePackets` in batches.
///
/// # Lifecycle rules that are enforced here
///
///   * **Generation.** `start()` and `stop()` bump `generation`; every delayed retry and every
///     completion handler checks it before touching a descriptor or a queue. A stopped bridge
///     cannot act, and a callback from a previous generation cannot schedule another one.
///   * **One failure report.** `didFail` makes the terminal path run once. The report is a
///     reason string handed to the provider, which applies its session rule before calling
///     `cancelTunnelWithError`; the bridge never cancels the session itself and never restarts
///     anything.
///   * **Bounded queues.** The uplink queue is admitted against `PacketFlowBudget` (packets and
///     bytes). It is the only unbounded-looking part of the bridge, and it is not unbounded: a
///     frame that does not fit is dropped new-first and counted. When the queue passes half the
///     budget the next `readPackets` is deferred until the write source drains it, so
///     NetworkExtension - not this process - holds the backlog under sustained pressure.
///   * **On-demand writes.** The write source is suspended while the core end is not writable
///     and resumed on the next descriptor event; there is no polling timer.
///   * **Optional memory gate.** A provider-owned, versioned `PacketFlowMemoryPolicy` can freeze
///     new uplink reads and/or tighten the existing admission budget. It never discards the
///     queued backlog or suspends the downlink. A `readPackets` completion already in flight may
///     still arrive once after the freeze; that settlement is counted. The clear gate is never
///     used as an action: this bridge slice has no "trim by dropping valid pending frames" verb.
///     Observable `pendingBytes` is admission backlog; retained counters include the sent prefix.
///   * **FD ownership.** `start()` returns the core end. libbox dups it immediately inside
///     `OpenInterface` and owns that copy. This class keeps its own copy of the core end for the
///     life of the bridge, because the descriptor number handed to libbox must stay valid until
///     libbox's `dup` returns and the bound call has no completion that says when that happened.
///     It is closed in `stop()` together with the pump end; three descriptors exist for two
///     logical ends and each is closed exactly once. The price is that this bridge cannot see the
///     peer close while it holds that copy: a peer-close is stopped silently, and the terminal
///     verdict comes from the Go bridge's own T03 report. Reporting it here as well would
///     double-report, and would misfire on a reload where the old device is closed on purpose.
///
/// # Stop ordering
///
/// The provider stops the core first and the bridge second. The reverse order would close the
/// socketpair under a running Go bridge, which sees a transport failure - a real failure report
/// for a stop the user asked for. The bridge itself is idempotent, so a second stop is free.
final class PacketFlowBridge {
    /// The observable cost and backlog of one bridge, logged once per session and on failure.
    struct Snapshot: Equatable {
        let packetsFromSystem: UInt64
        let bytesFromSystem: UInt64
        let packetsToCore: UInt64
        let bytesToCore: UInt64
        let packetsToSystem: UInt64
        let bytesToSystem: UInt64
        let readCallbacks: UInt64
        let systemWriteCalls: UInt64
        let maxSystemWriteBatch: Int
        let droppedToCore: UInt64
        let droppedToSystem: UInt64
        let sendWouldBlockCount: UInt64
        let receiveWouldBlockCount: UInt64
        let sendBackoffCount: UInt64
        let receiveBackoffCount: UInt64
        let transientFaultCount: UInt64
        let packetWriteRejectedCount: UInt64
        let pendingPackets: Int
        let pendingBytes: Int
        let peakPendingPackets: Int
        let peakPendingBytes: Int
        let socketBufferBytes: Int
        let readSourceSuspended: Bool
        let uplinkReadsDeferred: UInt64
        /// Bridge generation (also embedded in every delayed callback's guard).
        let generation: UInt64
        /// Optional memory gate, changed only on this bridge's serial queue.
        let appliedPolicyGeneration: UInt64
        let appliedPolicyVersion: UInt64
        let freezeReads: Bool
        let effectiveMaxPendingPackets: Int
        let effectiveMaxPendingBytes: Int
        let lastMemoryApplyResult: PacketFlowMemoryApplyResult?
        /// Backlog counters (`pendingPackets`/`pendingBytes`) count only frames not yet sent.
        /// Retained counters include the already-sent prefix still referenced by the array.
        let retainedPendingFrames: Int
        let retainedPendingBytes: Int
        /// Slot capacity of pendingToCore, not payload heap bytes. `capacityBytes` is an estimate
        /// (slot count * MemoryLayout<PendingFrame>.stride); actual Data allocation is not claimed.
        let pendingArrayCapacityFrames: Int
        let pendingArrayCapacityBytes: Int
        let receiveBufferBytes: Int
        let inFlightReadCallbacks: Int
        let frozenReadCallbacks: UInt64
    }

    enum BridgeError: LocalizedError {
        case systemCall(String, Int32)
        case stopped

        var errorDescription: String? {
            switch self {
            case let .systemCall(name, code):
                return "PacketFlow bridge \(name) failed (errno \(code))"
            case .stopped:
                return "PacketFlow bridge is stopped"
            }
        }
    }

    /// The part of `NEPacketTunnelFlow` the bridge uses, so the pump can be driven against a
    /// substitute away from a device.
    protocol Transport: AnyObject {
        func readPackets(completionHandler: @escaping ([Data], [NSNumber]) -> Void)
        func writePackets(_ packets: [Data], withProtocols protocols: [NSNumber]) -> Bool
    }

    private static let logger = Logger(category: "PacketFlowBridge")

    /// Requested `SO_SNDBUF`/`SO_RCVBUF` for both ends.
    ///
    /// The kernel doubles the request for its own bookkeeping and caps it by the `net.local.*`
    /// sysctls, so the effective value is read back and reported rather than assumed.
    private static let requestedSocketBufferBytes: Int32 = 1_024 * 1_024

    /// One downlink batch: at most this many frames are handed to `writePackets` in one call.
    private static let maxDrainBatch = 64

    /// One uplink callback is processed in this order: read -> frame -> flush. The whole batch is
    /// admitted against the budget, so a large NE batch cannot bypass it.
    private static let errnoTable = PacketFlowErrnoTable(
        eintr: EINTR,
        eagain: EAGAIN,
        ewouldblock: EWOULDBLOCK,
        enobufs: ENOBUFS,
        enomem: ENOMEM,
        epipe: EPIPE,
        econnreset: ECONNRESET,
        enotconn: ENOTCONN,
        ebadf: EBADF,
        econnrefused: ECONNREFUSED,
        enotsock: ENOTSOCK,
        eshutdown: ESHUTDOWN
    )

    private struct PendingFrame {
        let frame: Data
    }

    /// Closes the pump end after both dispatch sources have cancelled.
    ///
    /// DispatchSource cancellation is asynchronous even when the source is cancelled from its own
    /// queue, and a descriptor must not be closed while the source still references it. The
    /// counter is the barrier: the last of the two handlers closes the descriptor.
    private final class SourceCancellation {
        private let lock = NSLock()
        private var remaining = 2
        private var descriptor: Int32

        init(descriptor: Int32) {
            self.descriptor = descriptor
        }

        func sourceDidCancel() {
            lock.lock()
            remaining -= 1
            let shouldClose = remaining == 0
            let fd = descriptor
            if shouldClose {
                descriptor = -1
            }
            lock.unlock()
            if shouldClose, fd >= 0 {
                _ = Darwin.close(fd)
            }
        }
    }

    private let packetFlow: Transport
    private let mtu: Int
    private let budget: PacketFlowBudget
    private let faultWindow: PacketFlowFaultWindow
    private let onFailure: (String) -> Void
    private let logLine: (String) -> Void
    private let monotonicNanoseconds: () -> UInt64

    private let queue = DispatchQueue(label: "io.nekohasekan.sfa.packet-flow")
    private let queueKey = DispatchSpecificKey<UInt8>()

    private var flowFileDescriptor: Int32 = -1
    private var coreFileDescriptor: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var sourceCancellation: SourceCancellation?
    private var readSourceIsResumed = false
    private var writeSourceIsResumed = false

    private var running = false
    private var didFail = false
    private var generation: UInt64 = 0
    /// All memory-gate reads and writes happen on `queue` (or synchronously before start on it).
    private var memoryState = PacketFlowMemoryState()
    private var lastMemoryApplyResult: PacketFlowMemoryApplyResult?
    private var frozenReadCallbacks: UInt64 = 0
    private var flowReadOutstanding = false
    private var flowReadDeferred = false
    private var coreDrainScheduled = false
    private var drainBackoffScheduled = false
    private var flushBackoffScheduled = false
    private var consecutiveDrainPressure = 0
    private var consecutiveFlushPressure = 0
    private var uplinkFaults: PacketFlowFaultWindow
    private var downlinkFaults: PacketFlowFaultWindow
    private var receiveBuffer = [UInt8](
        repeating: 0,
        count: PacketFlowFrame.headerSize + PacketFlowFrame.maxIPPacketSize + 1
    )

    private var pendingToCore: [PendingFrame] = []
    private var pendingHead = 0
    private var pendingBytes = 0
    private var peakPendingPackets = 0
    private var peakPendingBytes = 0

    private var packetsFromSystem: UInt64 = 0
    private var bytesFromSystem: UInt64 = 0
    private var packetsToCore: UInt64 = 0
    private var bytesToCore: UInt64 = 0
    private var packetsToSystem: UInt64 = 0
    private var bytesToSystem: UInt64 = 0
    private var readCallbacks: UInt64 = 0
    private var systemWriteCalls: UInt64 = 0
    private var maxSystemWriteBatch = 0
    private var droppedToCore: UInt64 = 0
    private var droppedToSystem: UInt64 = 0
    private var sendWouldBlockCount: UInt64 = 0
    private var receiveWouldBlockCount: UInt64 = 0
    private var sendBackoffCount: UInt64 = 0
    private var receiveBackoffCount: UInt64 = 0
    private var transientFaultCount: UInt64 = 0
    private var packetWriteRejectedCount: UInt64 = 0
    private var uplinkReadsDeferred: UInt64 = 0
    private var socketBufferBytes = 0

    init(packetFlow: Transport,
         mtu: Int,
         budget: PacketFlowBudget = PacketFlowBudget(),
         faultWindow: PacketFlowFaultWindow = PacketFlowFaultWindow(),
         monotonicNanoseconds: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
         onFailure: @escaping (String) -> Void,
         logLine: @escaping (String) -> Void)
    {
        self.packetFlow = packetFlow
        self.mtu = PacketFlowFrame.packetSizeLimit(mtu: mtu)
        self.budget = budget
        self.faultWindow = faultWindow
        self.monotonicNanoseconds = monotonicNanoseconds
        self.onFailure = onFailure
        self.logLine = logLine
        self.uplinkFaults = faultWindow
        self.downlinkFaults = faultWindow
        queue.setSpecific(key: queueKey, value: 1)
    }

    deinit {
        stop()
    }

    /// Creates the socketpair and starts the pumps. Returns the descriptor libbox must read.
    ///
    /// The returned descriptor is this bridge's own copy of the core end. libbox dups it inside
    /// `OpenInterface` immediately after `openTun` returns; `stop()` closes this copy.
    func start(memoryPolicy: PacketFlowMemoryPolicy? = nil) throws -> Int32 {
        try onQueue {
            guard !running else {
                if let memoryPolicy {
                    lastMemoryApplyResult = applyMemoryPolicyOnQueue(memoryPolicy)
                }
                return coreFileDescriptor
            }
            var descriptors = [Int32](repeating: -1, count: 2)
            guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &descriptors) == 0 else {
                throw BridgeError.systemCall("socketpair", errno)
            }
            flowFileDescriptor = descriptors[0]
            coreFileDescriptor = descriptors[1]
            do {
                try configure(flowFileDescriptor)
                try configure(coreFileDescriptor)
            } catch {
                closeDescriptor(&flowFileDescriptor)
                closeDescriptor(&coreFileDescriptor)
                throw error
            }
            running = true
            didFail = false
            generation &+= 1
            memoryState.reset()
            lastMemoryApplyResult = nil
            frozenReadCallbacks = 0
            if let memoryPolicy {
                lastMemoryApplyResult = applyMemoryPolicyOnQueue(memoryPolicy)
            }
            uplinkFaults = faultWindow
            downlinkFaults = faultWindow
            installSources()
            scheduleFlowRead()
            logLine("PacketFlow fallback started (mtu \(mtu), socket buffers \(socketBufferBytes) bytes)")
            return coreFileDescriptor
        }
    }

    /// Stops the pumps and closes both descriptors this object owns. Idempotent.
    func stop() {
        onQueue {
            teardown()
        }
    }

    func snapshot() -> Snapshot {
        onQueue {
            makeSnapshot()
        }
    }

    /// Applies one optional memory policy on the bridge's serial queue. The queue is the sole
    /// owner of the gate; this call never touches the queue from inside a completion/source
    /// callback (onQueue is re-entrant for callbacks already running there).
    @discardableResult
    func applyMemoryPolicy(_ policy: PacketFlowMemoryPolicy) -> PacketFlowMemoryApplyResult {
        onQueue {
            guard running else {
                return PacketFlowMemoryApplyResult(
                    accepted: false,
                    applied: false,
                    reason: .bridgeStopped,
                    policyGeneration: policy.generation,
                    policyVersion: policy.version,
                    bridgeGeneration: generation,
                    appliedPolicyGeneration: memoryState.appliedGeneration,
                    appliedPolicyVersion: memoryState.appliedVersion
                )
            }
            return applyMemoryPolicyOnQueue(policy)
        }
    }

    private func applyMemoryPolicyOnQueue(_ policy: PacketFlowMemoryPolicy) -> PacketFlowMemoryApplyResult {
        let wasFrozen = memoryState.freezeReads
        let result = memoryState.apply(policy, baseBudget: budget, bridgeGeneration: generation)
        lastMemoryApplyResult = result
        if result.accepted, wasFrozen, !memoryState.freezeReads {
            // The gate state was already read inside this serial queue. Unfreezing re-arms only
            // the missing read request; the downlink write source was never suspended for it.
            scheduleFlowRead()
        }
        return result
    }

    /// Revokes the current gate for an owner generation that is being retired. The caller already
    /// records the retired generation in the provider store; this only clears the live bridge.
    @discardableResult
    func retireMemoryPolicy(_ policyGeneration: UInt64) -> PacketFlowMemoryApplyResult? {
        onQueue {
            guard running else {
                return nil
            }
            let wasFrozen = memoryState.freezeReads
            guard let result = memoryState.retire(
                generation: policyGeneration,
                bridgeGeneration: generation
            ) else {
                return nil
            }
            lastMemoryApplyResult = result
            if wasFrozen {
                scheduleFlowRead()
            }
            return result
        }
    }

    /// Public (module-independent) memory view over this bridge generation. `pendingBytes` is the
    /// admission backlog only; retained counters include the sent prefix still referenced by the
    /// array. Logical bytes only, never RSS.
    func memoryControlSnapshot() -> PacketFlowMemorySnapshot? {
        onQueue {
            guard running else { return nil }
            let effective = memoryState.effectiveBudget(baseBudget: budget)
            return PacketFlowMemorySnapshot(
                generation: generation,
                appliedPolicyGeneration: memoryState.appliedGeneration,
                appliedPolicyVersion: memoryState.appliedVersion,
                freezeReads: memoryState.freezeReads,
                maxPendingPackets: effective.maxPendingPackets,
                maxPendingBytes: effective.maxPendingBytes,
                pendingPackets: pendingToCore.count - pendingHead,
                pendingBytes: pendingBytes,
                retainedPendingFrames: pendingToCore.count,
                retainedPendingBytes: pendingToCore.reduce(0) { $0 + $1.frame.count },
                pendingArrayCapacityFrames: pendingToCore.capacity,
                pendingArrayCapacityBytes: pendingToCore.capacity * MemoryLayout<PendingFrame>.stride,
                receiveBufferBytes: receiveBuffer.count,
                inFlightReadCallbacks: flowReadOutstanding ? 1 : 0,
                frozenReadCallbacks: frozenReadCallbacks,
                droppedToCore: droppedToCore,
                droppedToSystem: droppedToSystem,
                lastApplyResult: lastMemoryApplyResult
            )
        }
    }

    // MARK: - Descriptor setup

    private func configure(_ descriptor: Int32) throws {
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw BridgeError.systemCall("fcntl(O_NONBLOCK)", errno)
        }
        let descriptorFlags = fcntl(descriptor, F_GETFD)
        guard descriptorFlags >= 0, fcntl(descriptor, F_SETFD, descriptorFlags | FD_CLOEXEC) == 0 else {
            throw BridgeError.systemCall("fcntl(FD_CLOEXEC)", errno)
        }
        // A send to a closed peer raises SIGPIPE unless this is set. The Go runtime normally
        // ignores SIGPIPE process-wide, but an extension is not a place to depend on which
        // runtime installed the last handler.
        var noSigPipe: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        configureSocketBuffer(descriptor, option: SO_RCVBUF)
        configureSocketBuffer(descriptor, option: SO_SNDBUF)
    }

    private func configureSocketBuffer(_ descriptor: Int32, option: Int32) {
        var requested = Self.requestedSocketBufferBytes
        let setResult = setsockopt(descriptor, SOL_SOCKET, option, &requested, socklen_t(MemoryLayout<Int32>.size))
        guard setResult == 0 else {
            logLine("PacketFlow bridge: setsockopt(\(option)) failed (errno \(errno)); the kernel default socket buffer is used")
            return
        }
        var confirmed: Int32 = 0
        var confirmedLength = socklen_t(MemoryLayout<Int32>.size)
        if getsockopt(descriptor, SOL_SOCKET, option, &confirmed, &confirmedLength) == 0 {
            socketBufferBytes = max(socketBufferBytes, Int(confirmed))
        }
    }

    private func installSources() {
        let cancellation = SourceCancellation(descriptor: flowFileDescriptor)
        sourceCancellation = cancellation
        // Core -> system: a readable socketpair carries frames the core wrote.
        let readSource = DispatchSource.makeReadSource(fileDescriptor: flowFileDescriptor, queue: queue)
        readSource.setEventHandler { [weak self] in
            self?.scheduleCoreDrain()
        }
        readSource.setCancelHandler {
            cancellation.sourceDidCancel()
        }
        self.readSource = readSource
        readSource.resume()
        readSourceIsResumed = true
        // System -> core: writable means the core's end has room for the pending frames.
        let writeSource = DispatchSource.makeWriteSource(fileDescriptor: flowFileDescriptor, queue: queue)
        writeSource.setEventHandler { [weak self] in
            self?.flushPendingToCore()
        }
        writeSource.setCancelHandler {
            cancellation.sourceDidCancel()
        }
        self.writeSource = writeSource
    }

    // MARK: - System -> core

    /// Asks NetworkExtension for the next batch of packets.
    ///
    /// One request is outstanding at a time. Reading is deferred while the uplink queue is over
    /// half the budget; the write source resumes it when the core drains the queue, which is how
    /// the system's own buffers become the backlog instead of this process's memory.
    private func scheduleFlowRead() {
        guard running, !memoryState.freezeReads, !flowReadOutstanding, !flowReadDeferred else { return }
        // A scheduled flush backoff skips `flushPendingToCore`, so the would-block path that
        // normally records the deferral did not run. Check the effective low-water mark before
        // every new read too: otherwise backoff lets further completions push the queue to its
        // admission cap and drop packets that NetworkExtension could still have held.
        deferFlowReadIfBacklogged()
        guard !flowReadDeferred else { return }
        flowReadOutstanding = true
        let requestGeneration = generation
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self else { return }
            self.queue.async {
                guard self.running, self.generation == requestGeneration else { return }
                self.flowReadOutstanding = false
                self.readCallbacks &+= 1
                if self.memoryState.freezeReads {
                    // This request was issued before the freeze. It is the one late in-flight
                    // completion allowed through; the next scheduleFlowRead is suppressed.
                    self.frozenReadCallbacks &+= 1
                }
                self.handleReadBatch(packets, protocols)
            }
        }
    }

    private func handleReadBatch(_ packets: [Data], _ protocols: [NSNumber]) {
        guard packets.count == protocols.count else {
            droppedToCore &+= UInt64(packets.count)
            noteTransientFault(direction: .toCore,
                               reason: "PacketFlow returned \(packets.count) packets and \(protocols.count) protocol families",
                               dropped: packets.count)
            scheduleFlowRead()
            return
        }
        for (packet, protocolNumber) in zip(packets, protocols) {
            packetsFromSystem &+= 1
            bytesFromSystem &+= UInt64(packet.count)
            guard let frame = PacketFlowFrame.encode(packet: packet,
                                                     protocolFamily: protocolNumber.int32Value,
                                                     mtu: mtu)
            else {
                droppedToCore &+= 1
                continue
            }
            enqueueToCore(frame)
        }
        flushPendingToCore()
        // `flushPendingToCore` clears the deferred flag when the queue drained; `scheduleFlowRead`
        // itself is a no-op while a read is outstanding or the queue is still over the low-water
        // mark, so there is exactly one call site per batch.
        scheduleFlowRead()
    }

    private func enqueueToCore(_ frame: Data) {
        let pendingPackets = pendingToCore.count - pendingHead
        let effectiveBudget = memoryState.effectiveBudget(baseBudget: budget)
        guard effectiveBudget.admits(pendingPackets: pendingPackets, pendingBytes: pendingBytes, frameBytes: frame.count) else {
            droppedToCore &+= 1
            return
        }
        pendingToCore.append(PendingFrame(frame: frame))
        pendingBytes += frame.count
        peakPendingPackets = max(peakPendingPackets, pendingPackets + 1)
        peakPendingBytes = max(peakPendingBytes, pendingBytes)
    }

    /// Sends the queued frames until the descriptor would block or the queue is empty.
    ///
    /// A partial send cannot happen on `SOCK_DGRAM` (a datagram is sent whole or not at all), so a
    /// return value other than the frame length is a terminal descriptor state.
    private func flushPendingToCore() {
        guard running, !flushBackoffScheduled else { return }
        var sentAny = false
        while pendingHead < pendingToCore.count {
            let pending = pendingToCore[pendingHead]
            let sendResult = pending.frame.withUnsafeBytes { bytes in
                sendWithErrno(flowFileDescriptor, bytes.baseAddress, bytes.count)
            }
            if sendResult.sent == pending.frame.count {
                pendingBytes -= pending.frame.count
                pendingHead += 1
                packetsToCore &+= 1
                bytesToCore &+= UInt64(pending.frame.count - PacketFlowFrame.headerSize)
                uplinkFaults.recordSuccess()
                sentAny = true
                continue
            }
            if sendResult.sent < 0, Self.errnoTable.isInterrupted(sendResult.errno) {
                continue
            }
            if sendResult.sent < 0, Self.errnoTable.isWouldBlock(sendResult.errno) {
                sendWouldBlockCount &+= 1
                compactPendingQueueIfNeeded()
                resumeWriteSourceIfNeeded()
                deferFlowReadIfBacklogged()
                return
            }
            if sendResult.sent < 0, Self.errnoTable.isResourcePressure(sendResult.errno) {
                compactPendingQueueIfNeeded()
                deferFlowReadIfBacklogged()
                scheduleFlushBackoff()
                return
            }
            let error = BridgeError.systemCall("send", sendResult.errno)
            if Self.errnoTable.isPeerGone(sendResult.errno) {
                // Silent: the core's own bridge reports a terminal transport failure through T03.
                // Reporting here as well would double-report the same event and could race a
                // reload in which the core has closed the old device on purpose.
                stopForPeerClose()
                return
            }
            pendingBytes -= pending.frame.count
            pendingHead += 1
            droppedToCore &+= 1
            compactPendingQueueIfNeeded()
            noteTransientFault(direction: .toCore, reason: error.localizedDescription, dropped: 1)
            guard running else { return }
            deferFlowReadIfBacklogged()
            scheduleFlushBackoff()
            return
        }
        // R3: a fully drained queue no longer references any sent prefix or Data. Release the
        // backing slot storage too, and let the next snapshot observe the real capacity drop.
        pendingToCore.removeAll(keepingCapacity: false)
        pendingHead = 0
        pendingBytes = 0
        if sentAny {
            consecutiveFlushPressure = 0
        }
        suspendWriteSourceIfNeeded()
        if flowReadDeferred {
            flowReadDeferred = false
            uplinkReadsDeferred &+= 1
            scheduleFlowRead()
        }
    }

    private func deferFlowReadIfBacklogged() {
        guard !flowReadDeferred else { return }
        let pendingPackets = pendingToCore.count - pendingHead
        guard memoryState.shouldDeferRead(pendingPackets: pendingPackets, baseBudget: budget) else { return }
        flowReadDeferred = true
        uplinkReadsDeferred &+= 1
    }

    private func compactPendingQueueIfNeeded() {
        guard pendingHead > 0, pendingHead >= 256 || pendingHead * 2 >= pendingToCore.count else {
            return
        }
        pendingToCore.removeFirst(pendingHead)
        pendingHead = 0
    }

    // MARK: - Core -> system

    private func scheduleCoreDrain() {
        guard running, !coreDrainScheduled else { return }
        coreDrainScheduled = true
        let scheduledGeneration = generation
        queue.async { [weak self] in
            guard let self else { return }
            guard self.running, self.generation == scheduledGeneration else { return }
            self.coreDrainScheduled = false
            if self.drainCorePackets() {
                self.scheduleCoreDrain()
            }
        }
    }

    /// Drains one batch of frames and hands them to NetworkExtension as one `writePackets` call.
    ///
    /// - Returns: whether the socketpair is likely to have more data now, so the drain runs again
    ///   without waiting for another readability event.
    private func drainCorePackets() -> Bool {
        guard running else { return false }
        var packets: [Data] = []
        var protocols: [NSNumber] = []
        var resourcePressure = false

        for _ in 0 ..< Self.maxDrainBatch {
            let received = receiveBuffer.withUnsafeMutableBytes { buffer in
                recvWithErrno(flowFileDescriptor, buffer.baseAddress, buffer.count)
            }
            if received.count == 0 {
                // A zero-length datagram is not a frame: on a connected socketpair it is the
                // peer's shutdown. Stop the pump silently; the core side owns the failure report.
                stopForPeerClose()
                return false
            }
            if received.count < 0, Self.errnoTable.isInterrupted(received.errno) {
                continue
            }
            if received.count < 0, Self.errnoTable.isWouldBlock(received.errno) {
                receiveWouldBlockCount &+= 1
                consecutiveDrainPressure = 0
                break
            }
            if received.count < 0, Self.errnoTable.isResourcePressure(received.errno) {
                resourcePressure = true
                break
            }
            if received.count < 0 {
                let error = BridgeError.systemCall("recv", received.errno)
                if Self.errnoTable.isPeerGone(received.errno) {
                    stopForPeerClose()
                    return false
                }
                noteTransientFault(direction: .toSystem, reason: error.localizedDescription, dropped: 0)
                guard running else { return false }
                resourcePressure = true
                break
            }
            guard received.count > PacketFlowFrame.headerSize else {
                droppedToSystem &+= 1
                continue
            }
            // The receive buffer is one byte larger than the largest legal frame, so a full
            // buffer means the datagram was truncated by the kernel and must not be forwarded.
            guard received.count <= PacketFlowFrame.headerSize + mtu else {
                droppedToSystem &+= 1
                continue
            }
            let decoded: (packet: Data, protocolFamily: Int32)? = receiveBuffer.withUnsafeBytes { raw in
                guard let family = PacketFlowFrame.protocolFamily(fromHeader: raw) else { return nil }
                let packet = Data(
                    bytes: raw.baseAddress!.advanced(by: PacketFlowFrame.headerSize),
                    count: received.count - PacketFlowFrame.headerSize
                )
                return (packet, family)
            }
            guard let decoded else {
                droppedToSystem &+= 1
                continue
            }
            packets.append(decoded.packet)
            protocols.append(NSNumber(value: decoded.protocolFamily))
        }

        if !packets.isEmpty {
            let accepted = packetFlow.writePackets(packets, withProtocols: protocols)
            systemWriteCalls &+= 1
            maxSystemWriteBatch = max(maxSystemWriteBatch, packets.count)
            if accepted {
                packetsToSystem &+= UInt64(packets.count)
                for packet in packets {
                    bytesToSystem &+= UInt64(packet.count)
                }
                downlinkFaults.recordSuccess()
            } else {
                // The platform refused the whole batch (it returns NO by contract when the
                // interface cannot take it). Retry from the next readability event; a refusal
                // that persists becomes the sustained-fault failure below.
                droppedToSystem &+= UInt64(packets.count)
                packetWriteRejectedCount &+= 1
                noteTransientFault(direction: .toSystem,
                                   reason: "PacketFlow rejected \(packets.count) packet(s) going to the system",
                                   dropped: packets.count)
                guard running else { return false }
                scheduleDrainBackoff()
                return false
            }
        }

        if resourcePressure {
            scheduleDrainBackoff()
            return false
        }
        return !packets.isEmpty && packets.count == Self.maxDrainBatch
    }

    // MARK: - Sources, backoff and failure

    private func resumeWriteSourceIfNeeded() {
        guard let writeSource, !writeSourceIsResumed else { return }
        writeSourceIsResumed = true
        writeSource.resume()
    }

    private func suspendWriteSourceIfNeeded() {
        guard let writeSource, writeSourceIsResumed else { return }
        writeSource.suspend()
        writeSourceIsResumed = false
    }

    private func resumeReadSourceIfNeeded() {
        guard let readSource, !readSourceIsResumed else { return }
        readSourceIsResumed = true
        readSource.resume()
    }

    private func suspendReadSourceIfNeeded() {
        guard let readSource, readSourceIsResumed else { return }
        readSource.suspend()
        readSourceIsResumed = false
    }

    private enum Direction: String {
        case toCore = "to the core"
        case toSystem = "to the system"
    }

    private func scheduleDrainBackoff() {
        suspendReadSourceIfNeeded()
        guard !drainBackoffScheduled else { return }
        drainBackoffScheduled = true
        consecutiveDrainPressure += 1
        let scheduledGeneration = generation
        let delay = PacketFlowBackoff().delayNanoseconds(consecutivePressure: consecutiveDrainPressure)
        receiveBackoffCount &+= 1
        queue.asyncAfter(deadline: .now() + .nanoseconds(Int(delay))) { [weak self] in
            guard let self, self.running, self.generation == scheduledGeneration else { return }
            self.drainBackoffScheduled = false
            self.resumeReadSourceIfNeeded()
            self.scheduleCoreDrain()
        }
    }

    private func scheduleFlushBackoff() {
        suspendWriteSourceIfNeeded()
        guard !flushBackoffScheduled else { return }
        flushBackoffScheduled = true
        consecutiveFlushPressure += 1
        let scheduledGeneration = generation
        let delay = PacketFlowBackoff().delayNanoseconds(consecutivePressure: consecutiveFlushPressure)
        sendBackoffCount &+= 1
        queue.asyncAfter(deadline: .now() + .nanoseconds(Int(delay))) { [weak self] in
            guard let self, self.running, self.generation == scheduledGeneration else { return }
            self.flushBackoffScheduled = false
            self.flushPendingToCore()
        }
    }

    /// Counts a fault that does not, by itself, end the bridge.
    ///
    /// A streak that lasts longer than `PacketFlowFaultWindow` becomes terminal: a bridge that
    /// works on no packet while both syscalls keep failing is a tunnel that is connected and
    /// carries nothing, and leaving it up is worse than reporting it. A success resets the streak.
    private func noteTransientFault(direction: Direction, reason: String, dropped: Int) {
        transientFaultCount &+= 1
        let now = monotonicNanoseconds()
        let sustained: Bool
        let streak: UInt64
        switch direction {
        case .toCore:
            sustained = uplinkFaults.recordFault(at: now)
            streak = uplinkFaults.faultsInStreak
        case .toSystem:
            sustained = downlinkFaults.recordFault(at: now)
            streak = downlinkFaults.faultsInStreak
        }
        if sustained {
            fail(BridgeError.stopped,
                 reason: "no packet got through \(direction.rawValue) for \(faultWindow.limitDescription) "
                     + "(\(streak) faults in a row)")
            return
        }
        if Self.shouldLogTransientFault(transientFaultCount) {
            logLine("PacketFlow bridge: \(reason); dropped \(dropped) packet(s) going \(direction.rawValue), "
                + "the tunnel stays up (fault \(transientFaultCount))")
        }
    }

    /// The socketpair's peer is gone. This is not reported: the Go bridge reports a terminal
    /// transport failure through T03 once, and a reload closes the old device on purpose. The
    /// pump stops so nothing spins on a dead descriptor.
    private func stopForPeerClose() {
        guard running else { return }
        logLine("PacketFlow bridge: the core closed its end of the socketpair; the pump stopped")
        teardown()
    }

    private func fail(_ error: Error, reason: String) {
        guard !didFail else { return }
        didFail = true
        let snapshot = makeSnapshot()
        Self.logger.error("PacketFlow bridge failed: \(error.localizedDescription, privacy: .public)")
        logLine("PacketFlow bridge failed: \(error.localizedDescription); \(reason); "
            + Self.describe(snapshot))
        teardown()
        onFailure("\(error.localizedDescription); \(reason)")
    }

    private func teardown() {
        guard running || flowFileDescriptor >= 0 || coreFileDescriptor >= 0 else { return }
        if running {
            // One line per bridge life: this is the syscall/batch/drop record the device
            // acceptance run reads, and it is also the only place a normal stop says how much the
            // fallback actually carried.
            logLine("PacketFlow fallback stopped; " + Self.describe(makeSnapshot()))
        }
        running = false
        generation &+= 1
        coreDrainScheduled = false
        drainBackoffScheduled = false
        flushBackoffScheduled = false
        consecutiveDrainPressure = 0
        consecutiveFlushPressure = 0
        flowReadOutstanding = false
        flowReadDeferred = false
        uplinkFaults = faultWindow
        downlinkFaults = faultWindow
        pendingToCore.removeAll(keepingCapacity: false)
        pendingHead = 0
        pendingBytes = 0
        if let writeSource {
            if !writeSourceIsResumed {
                writeSource.resume()
            }
            writeSource.cancel()
            self.writeSource = nil
            writeSourceIsResumed = false
        }
        if let readSource {
            if !readSourceIsResumed {
                readSource.resume()
            }
            readSource.cancel()
            self.readSource = nil
            readSourceIsResumed = false
        }
        // The pump end is closed by the last source cancel handler; this object's own copy of the
        // core end is independent of the sources and is closed here.
        flowFileDescriptor = -1
        sourceCancellation = nil
        closeDescriptor(&coreFileDescriptor)
    }

    private func closeDescriptor(_ descriptor: inout Int32) {
        if descriptor >= 0 {
            _ = Darwin.close(descriptor)
            descriptor = -1
        }
    }

    // MARK: - Syscalls

    private func sendWithErrno(_ descriptor: Int32, _ buffer: UnsafeRawPointer?, _ length: Int) -> (sent: Int, errno: Int32) {
        let result = Darwin.send(descriptor, buffer, length, MSG_DONTWAIT)
        return (result, result < 0 ? errno : 0)
    }

    private func recvWithErrno(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer?, _ length: Int) -> (count: Int, errno: Int32) {
        let result = Darwin.recv(descriptor, buffer, length, MSG_DONTWAIT)
        return (result, result < 0 ? errno : 0)
    }

    // MARK: - Helpers

    private func onQueue<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            return try body()
        }
        return try queue.sync(execute: body)
    }

    private func makeSnapshot() -> Snapshot {
        let effectiveBudget = memoryState.effectiveBudget(baseBudget: budget)
        let pendingFrames = pendingToCore.count
        let pendingFrameBytes = pendingToCore.reduce(0) { $0 + $1.frame.count }
        let arrayCapacityFrames = pendingToCore.capacity
        return Snapshot(
            packetsFromSystem: packetsFromSystem,
            bytesFromSystem: bytesFromSystem,
            packetsToCore: packetsToCore,
            bytesToCore: bytesToCore,
            packetsToSystem: packetsToSystem,
            bytesToSystem: bytesToSystem,
            readCallbacks: readCallbacks,
            systemWriteCalls: systemWriteCalls,
            maxSystemWriteBatch: maxSystemWriteBatch,
            droppedToCore: droppedToCore,
            droppedToSystem: droppedToSystem,
            sendWouldBlockCount: sendWouldBlockCount,
            receiveWouldBlockCount: receiveWouldBlockCount,
            sendBackoffCount: sendBackoffCount,
            receiveBackoffCount: receiveBackoffCount,
            transientFaultCount: transientFaultCount,
            packetWriteRejectedCount: packetWriteRejectedCount,
            pendingPackets: pendingToCore.count - pendingHead,
            pendingBytes: pendingBytes,
            peakPendingPackets: peakPendingPackets,
            peakPendingBytes: peakPendingBytes,
            socketBufferBytes: socketBufferBytes,
            readSourceSuspended: !readSourceIsResumed,
            uplinkReadsDeferred: uplinkReadsDeferred,
            generation: generation,
            appliedPolicyGeneration: memoryState.appliedGeneration,
            appliedPolicyVersion: memoryState.appliedVersion,
            freezeReads: memoryState.freezeReads,
            effectiveMaxPendingPackets: effectiveBudget.maxPendingPackets,
            effectiveMaxPendingBytes: effectiveBudget.maxPendingBytes,
            lastMemoryApplyResult: lastMemoryApplyResult,
            retainedPendingFrames: pendingFrames,
            retainedPendingBytes: pendingFrameBytes,
            pendingArrayCapacityFrames: arrayCapacityFrames,
            pendingArrayCapacityBytes: arrayCapacityFrames * MemoryLayout<PendingFrame>.stride,
            receiveBufferBytes: receiveBuffer.count,
            inFlightReadCallbacks: flowReadOutstanding ? 1 : 0,
            frozenReadCallbacks: frozenReadCallbacks
        )
    }

    private static func shouldLogTransientFault(_ occurrence: UInt64) -> Bool {
        guard occurrence > 0 else { return false }
        var remaining = occurrence
        while remaining % 10 == 0 {
            remaining /= 10
        }
        return remaining == 1
    }

    static func describe(_ snapshot: Snapshot) -> String {
        "system->core \(snapshot.packetsToCore)/\(snapshot.packetsFromSystem) packets "
            + "(\(snapshot.bytesToCore)/\(snapshot.bytesFromSystem) B), "
            + "core->system \(snapshot.packetsToSystem) packets (\(snapshot.bytesToSystem) B), "
            + "batches \(snapshot.readCallbacks)/\(snapshot.systemWriteCalls) max \(snapshot.maxSystemWriteBatch), "
            + "dropped \(snapshot.droppedToCore)+\(snapshot.droppedToSystem) "
            + "(rejected \(snapshot.packetWriteRejectedCount)), "
            + "pending peak \(snapshot.peakPendingPackets)/\(snapshot.peakPendingBytes) B, "
            + "would-block \(snapshot.sendWouldBlockCount)/\(snapshot.receiveWouldBlockCount), "
            + "backoff \(snapshot.sendBackoffCount)/\(snapshot.receiveBackoffCount), "
            + "faults \(snapshot.transientFaultCount), deferred reads \(snapshot.uplinkReadsDeferred), "
            + "retained \(snapshot.retainedPendingFrames)/\(snapshot.retainedPendingBytes) B "
            + "slots \(snapshot.pendingArrayCapacityFrames), "
            + "memory v\(snapshot.appliedPolicyVersion) g\(snapshot.appliedPolicyGeneration) "
            + "freeze \(snapshot.freezeReads) caps \(snapshot.effectiveMaxPendingPackets)/\(snapshot.effectiveMaxPendingBytes), "
            + "frozen read callbacks \(snapshot.frozenReadCallbacks)"
    }
}

extension NEPacketTunnelFlow: PacketFlowBridge.Transport {}
