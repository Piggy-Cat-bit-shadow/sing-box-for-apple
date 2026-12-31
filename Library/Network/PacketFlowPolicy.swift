import Foundation

/// The wire format of the handed-over PacketFlow transport (HK-P1-04).
///
/// # The contract with the Go side
///
/// A PacketFlow fallback hands the core one end of an `AF_UNIX`/`SOCK_DGRAM` socketpair. Every
/// datagram on it is one frame:
///
///     | 4-byte big-endian Darwin protocol family | one IP packet |
///
/// The family is `AF_INET` (2) or `AF_INET6` (30), i.e. the same numbers `NEPacketTunnelFlow`
/// reports in its `protocols` array. The Go side decodes the header in `tun_packetflow_tun.go`
/// and the frame encoder this file is the platform half of was matched against is its
/// `encodeFrame`/`decodeFrame` pair. The frame must contain exactly one packet: a datagram socket
/// preserves message boundaries, so there is no length prefix and no continuation.
///
/// # Why the checks are here
///
/// A malformed frame is not a routing problem, it is a bridge defect: a wrong family would make
/// the core treat an IPv6 packet as IPv4, a short header would make it read a length that is not
/// there, and an oversized datagram means the socket buffer truncated it (a datagram receive that
/// fills the buffer discards the remainder). All of them are rejected before a packet reaches the
/// stack, so the failure is counted rather than misinterpreted.
public enum PacketFlowFrame {
    /// One big-endian `UInt32` family header.
    public static let headerSize = 4

    /// The largest IP packet either family can carry.
    public static let maxIPPacketSize = 65_535

    /// The largest legal frame.
    public static let maxFrameSize = headerSize + maxIPPacketSize

    /// Darwin's `AF_INET`. Spelled out because this file has no Darwin import: the tests and the
    /// bridge both run on hosts where the constant may not be available, and the value is ABI.
    public static let ipv4Family: Int32 = 2

    /// Darwin's `AF_INET6`.
    public static let ipv6Family: Int32 = 30

    /// The `protocols` value a packet must be reported with, derived from its own version nibble.
    ///
    /// This is also the check that catches a family header that disagrees with the packet it
    /// carries; `NEPacketTunnelFlow` already derives the array from the packets, so an encode that
    /// receives a mismatched pair is a caller defect.
    public static func supportedFamily(_ family: Int32) -> Bool {
        family == ipv4Family || family == ipv6Family
    }

    /// The family implied by the first byte of an IP packet, or nil when it is neither 4 nor 6.
    public static func family(ofIPVersion version: UInt8) -> Int32? {
        switch version {
        case 4:
            return ipv4Family
        case 6:
            return ipv6Family
        default:
            return nil
        }
    }

    /// Encodes one datagram for the core.
    ///
    /// Returns nil for an empty packet, a packet larger than `mtu` (or the protocol maximum when
    /// `mtu` is zero), an unsupported family, or a family that disagrees with the packet's own
    /// version. The caller counts the drop; nothing throws on a packet boundary.
    public static func encode(packet: Data, protocolFamily: Int32, mtu: Int) -> Data? {
        guard !packet.isEmpty, let packetVersion = packet.first,
              let packetFamily = family(ofIPVersion: packetVersion >> 4),
              packetFamily == protocolFamily
        else {
            return nil
        }
        let limit = packetSizeLimit(mtu: mtu)
        guard packet.count <= limit else {
            return nil
        }
        var header = UInt32(bitPattern: protocolFamily).bigEndian
        var frame = Data(bytes: &header, count: headerSize)
        frame.append(packet)
        return frame
    }

    /// Decodes one datagram from the core.
    ///
    /// Returns nil for a frame that cannot be forwarded: a short header, a payload longer than the
    /// negotiated MTU (which a datagram receive may have truncated), an unknown family, a family
    /// that does not match the IP version, or an empty packet. `mtu <= 0` means the protocol
    /// maximum.
    public static func decode(frame: Data, mtu: Int) -> (packet: Data, protocolFamily: Int32)? {
        guard frame.count > headerSize else {
            return nil
        }
        let limit = packetSizeLimit(mtu: mtu)
        guard frame.count - headerSize <= limit else {
            return nil
        }
        let family = frame.withUnsafeBytes { protocolFamily(fromHeader: $0) }
        guard let family else {
            return nil
        }
        let packet = Data(frame.dropFirst(headerSize))
        guard let packetVersion = packet.first,
              Self.family(ofIPVersion: packetVersion >> 4) == family
        else {
            return nil
        }
        return (packet, family)
    }

    /// Reads the family header from a receive buffer without copying the payload.
    public static func protocolFamily(fromHeader header: UnsafeRawBufferPointer) -> Int32? {
        guard header.count >= headerSize else {
            return nil
        }
        var rawFamily: UInt32 = 0
        withUnsafeMutableBytes(of: &rawFamily) { destination in
            destination.copyBytes(from: UnsafeRawBufferPointer(rebasing: header[0 ..< headerSize]))
        }
        let family = Int32(bitPattern: UInt32(bigEndian: rawFamily))
        return supportedFamily(family) ? family : nil
    }

    /// The largest packet a frame may carry for a configured MTU.
    public static func packetSizeLimit(mtu: Int) -> Int {
        guard mtu > 0 else {
            return maxIPPacketSize
        }
        return min(mtu, maxIPPacketSize)
    }
}

/// The uplink queue budget: what the bridge may hold while the core's end is not writable.
///
/// Both limits are required. A packet-only limit lets a burst of full-size packets hold tens of
/// megabytes; a byte-only limit lets a burst of tiny packets hold a million queue entries. The
/// budget is admission-only - a frame is accepted whole or dropped whole - and the drop is
/// counted as "newest first", because an overloaded tunnel should not also replay stale packets.
public struct PacketFlowBudget {
    /// The reference budget from the T07 contract.
    public static let defaultMaxPendingPackets = 1_024

    /// The reference byte budget from the T07 contract (4 MiB).
    public static let defaultMaxPendingBytes = 4 * 1_024 * 1_024

    /// The floor a configured byte budget is clamped to, so a one-packet queue is still possible.
    public static let minimumMaxPendingBytes = 4_096

    public let maxPendingPackets: Int
    public let maxPendingBytes: Int

    public init(maxPendingPackets: Int = PacketFlowBudget.defaultMaxPendingPackets,
                maxPendingBytes: Int = PacketFlowBudget.defaultMaxPendingBytes)
    {
        self.maxPendingPackets = max(1, maxPendingPackets)
        self.maxPendingBytes = max(Self.minimumMaxPendingBytes, maxPendingBytes)
    }

    /// Whether one more frame of `frameBytes` fits.
    public func admits(pendingPackets: Int, pendingBytes: Int, frameBytes: Int) -> Bool {
        guard pendingPackets >= 0, pendingBytes >= 0, frameBytes > 0 else {
            return false
        }
        return pendingPackets < maxPendingPackets && pendingBytes + frameBytes <= maxPendingBytes
    }

    /// Whether the queue has drained far enough to resume reading the platform flow.
    ///
    /// Resuming only below half the budget is deliberate: resuming at the exact limit would read
    /// one batch, drop part of it and stop again, which is a busy loop under sustained pressure.
    public func shouldResumeUplink(pendingPackets: Int) -> Bool {
        pendingPackets <= maxPendingPackets / 2
    }
}

/// Optional, additive memory gate for the Swift PacketFlow fallback.
///
/// It is deliberately a gate rather than an online trim: this slice never discards an already
/// queued packet. A frozen bridge stops issuing new `readPackets` calls and lets the existing
/// backlog drain. A completion already in flight at the freeze instant may still arrive; the
/// bridge admits that one batch under this policy and records it in `frozenReadCallbacks`.
/// Lowering a cap only tightens the existing newest-first admission check; it never enlarges
/// the configured `PacketFlowBudget` and never removes already retained frames.
///
/// `generation` is the owner/generation token supplied by the control plane. It is monotonic
/// across owner replacements. Within one generation `version` is strictly increasing.
public struct PacketFlowMemoryPolicy: Equatable {
    public let generation: UInt64
    public let version: UInt64
    public let freezeReads: Bool
    /// nil leaves the bridge's configured packet cap unchanged; a value can only lower it.
    public let maxPendingPackets: Int?
    /// nil leaves the bridge's configured byte cap unchanged; a value can only lower it.
    public let maxPendingBytes: Int?

    public init(generation: UInt64,
                version: UInt64,
                freezeReads: Bool = false,
                maxPendingPackets: Int? = nil,
                maxPendingBytes: Int? = nil)
    {
        self.generation = generation
        self.version = version
        self.freezeReads = freezeReads
        self.maxPendingPackets = maxPendingPackets
        self.maxPendingBytes = maxPendingBytes
    }

    public var isValid: Bool {
        guard generation > 0, version > 0 else {
            return false
        }
        if let maxPendingPackets, maxPendingPackets <= 0 {
            return false
        }
        if let maxPendingBytes, maxPendingBytes < PacketFlowBudget.minimumMaxPendingBytes {
            return false
        }
        return true
    }

    /// The tighter effective budget. The bridge's configured cap is always an upper bound.
    public func effectiveBudget(from baseBudget: PacketFlowBudget) -> PacketFlowBudget {
        PacketFlowBudget(
            maxPendingPackets: min(baseBudget.maxPendingPackets,
                                   maxPendingPackets ?? baseBudget.maxPendingPackets),
            maxPendingBytes: min(baseBudget.maxPendingBytes,
                                 maxPendingBytes ?? baseBudget.maxPendingBytes)
        )
    }
}

public enum PacketFlowMemoryApplyReason: String, Equatable {
    case applied
    case unchanged
    case retired
    case storedForNextBridge
    case bridgeStopped
    case staleGeneration
    case staleVersion
    case invalidPolicy
}

/// Result of offering one policy to the receiver/bridge. `accepted` means the generation/version
/// passed the receiver's ordering check; `applied` means a live bridge's serial queue now holds
/// that policy. A valid policy stored while no fallback bridge exists is accepted but not applied.
public struct PacketFlowMemoryApplyResult: Equatable {
    public let accepted: Bool
    public let applied: Bool
    public let reason: PacketFlowMemoryApplyReason
    public let policyGeneration: UInt64
    public let policyVersion: UInt64
    public let bridgeGeneration: UInt64
    public let appliedPolicyGeneration: UInt64
    public let appliedPolicyVersion: UInt64

    public init(accepted: Bool,
                applied: Bool,
                reason: PacketFlowMemoryApplyReason,
                policyGeneration: UInt64,
                policyVersion: UInt64,
                bridgeGeneration: UInt64,
                appliedPolicyGeneration: UInt64,
                appliedPolicyVersion: UInt64)
    {
        self.accepted = accepted
        self.applied = applied
        self.reason = reason
        self.policyGeneration = policyGeneration
        self.policyVersion = policyVersion
        self.bridgeGeneration = bridgeGeneration
        self.appliedPolicyGeneration = appliedPolicyGeneration
        self.appliedPolicyVersion = appliedPolicyVersion
    }
}

/// Queue-owned memory gate state. The bridge mutates this only from its serial queue.
///
/// Generation replacement is ordered: a newer owner generation starts a new version epoch.
/// Within one generation versions are strict; an equal/older offer cannot rewrite the active
/// policy and an older generation is stale no matter how large its version looks.
public struct PacketFlowMemoryState: Equatable {
    public private(set) var appliedGeneration: UInt64 = 0
    public private(set) var appliedVersion: UInt64 = 0
    public private(set) var freezeReads = false
    private var pendingPacketsCap: Int?
    private var pendingBytesCap: Int?
    /// Highest owner generation explicitly retired. It is monotonic for the life of the state:
    /// clearing the applied gate (including at a new bridge start) must not re-open a retired
    /// generation to a late apply that lost the race with the retirement.
    private var retiredGeneration: UInt64 = 0

    public init() {}

    public mutating func reset() {
        clearAppliedState()
    }

    private mutating func clearAppliedState() {
        appliedGeneration = 0
        appliedVersion = 0
        freezeReads = false
        pendingPacketsCap = nil
        pendingBytesCap = nil
    }

    public func effectiveBudget(baseBudget: PacketFlowBudget) -> PacketFlowBudget {
        PacketFlowBudget(
            maxPendingPackets: min(baseBudget.maxPendingPackets,
                                   pendingPacketsCap ?? baseBudget.maxPendingPackets),
            maxPendingBytes: min(baseBudget.maxPendingBytes,
                                 pendingBytesCap ?? baseBudget.maxPendingBytes)
        )
    }

    /// Whether a new uplink read must stay deferred at this backlog.
    ///
    /// The low-water mark belongs to the effective (possibly tightened) budget, not the bridge's
    /// configured base budget. The bridge consults this before every `readPackets` request: a
    /// flush that is waiting for its backoff skips the would-block path that normally records the
    /// deferral, so without this check further completions can push the queue to its admission
    /// cap and drop packets NetworkExtension could still have held.
    public func shouldDeferRead(pendingPackets: Int, baseBudget: PacketFlowBudget) -> Bool {
        !effectiveBudget(baseBudget: baseBudget).shouldResumeUplink(pendingPackets: pendingPackets)
    }

    public mutating func apply(_ policy: PacketFlowMemoryPolicy,
                               baseBudget: PacketFlowBudget,
                               bridgeGeneration: UInt64) -> PacketFlowMemoryApplyResult
    {
        func result(accepted: Bool, applied: Bool, _ reason: PacketFlowMemoryApplyReason) -> PacketFlowMemoryApplyResult {
            PacketFlowMemoryApplyResult(
                accepted: accepted,
                applied: applied,
                reason: reason,
                policyGeneration: policy.generation,
                policyVersion: policy.version,
                bridgeGeneration: bridgeGeneration,
                appliedPolicyGeneration: appliedGeneration,
                appliedPolicyVersion: appliedVersion
            )
        }
        guard policy.isValid else {
            return result(accepted: false, applied: false, .invalidPolicy)
        }
        if policy.generation <= retiredGeneration {
            return result(accepted: false, applied: false, .staleGeneration)
        }
        if policy.generation < appliedGeneration {
            return result(accepted: false, applied: false, .staleGeneration)
        }
        if policy.generation == appliedGeneration, policy.version < appliedVersion {
            return result(accepted: false, applied: false, .staleVersion)
        }
        if policy.generation == appliedGeneration, policy.version == appliedVersion {
            return result(accepted: true, applied: true, .unchanged)
        }
        appliedGeneration = policy.generation
        appliedVersion = policy.version
        freezeReads = policy.freezeReads
        pendingPacketsCap = policy.maxPendingPackets
        pendingBytesCap = policy.maxPendingBytes
        return result(accepted: true, applied: true, .applied)
    }

    /// Clears the gate only when it still belongs to the named owner generation. A delayed
    /// retirement from an old owner therefore cannot clear a successor's already-applied policy.
    /// Returns nil when the named generation is not the one currently applied.
    public mutating func retire(generation: UInt64,
                                bridgeGeneration: UInt64) -> PacketFlowMemoryApplyResult?
    {
        guard generation != 0 else {
            return nil
        }
        // The provider retired this generation before calling here; record the fence even when
        // the generation's first or latest apply has not reached this queue yet. A later apply
        // for it then sees `.staleGeneration` instead of re-installing a gate already retired.
        retiredGeneration = max(retiredGeneration, generation)
        guard appliedGeneration == generation else {
            return nil
        }
        let version = appliedVersion
        clearAppliedState()
        return PacketFlowMemoryApplyResult(
            accepted: true,
            applied: true,
            reason: .retired,
            policyGeneration: generation,
            policyVersion: version,
            bridgeGeneration: bridgeGeneration,
            appliedPolicyGeneration: appliedGeneration,
            appliedPolicyVersion: appliedVersion
        )
    }
}

/// Public, read-only memory view returned by the optional bridge receiver. All byte counts are
/// logical retained bytes (the sum of Data counts still reachable from `pendingToCore`), not RSS.
public struct PacketFlowMemorySnapshot: Equatable {
    public let generation: UInt64
    public let appliedPolicyGeneration: UInt64
    public let appliedPolicyVersion: UInt64
    public let freezeReads: Bool
    public let maxPendingPackets: Int
    public let maxPendingBytes: Int
    public let pendingPackets: Int
    public let pendingBytes: Int
    public let retainedPendingFrames: Int
    public let retainedPendingBytes: Int
    public let pendingArrayCapacityFrames: Int
    public let pendingArrayCapacityBytes: Int
    public let receiveBufferBytes: Int
    public let inFlightReadCallbacks: Int
    public let frozenReadCallbacks: UInt64
    public let droppedToCore: UInt64
    public let droppedToSystem: UInt64
    public let lastApplyResult: PacketFlowMemoryApplyResult?

    public init(generation: UInt64,
                appliedPolicyGeneration: UInt64,
                appliedPolicyVersion: UInt64,
                freezeReads: Bool,
                maxPendingPackets: Int,
                maxPendingBytes: Int,
                pendingPackets: Int,
                pendingBytes: Int,
                retainedPendingFrames: Int,
                retainedPendingBytes: Int,
                pendingArrayCapacityFrames: Int,
                pendingArrayCapacityBytes: Int,
                receiveBufferBytes: Int,
                inFlightReadCallbacks: Int,
                frozenReadCallbacks: UInt64,
                droppedToCore: UInt64,
                droppedToSystem: UInt64,
                lastApplyResult: PacketFlowMemoryApplyResult?)
    {
        self.generation = generation
        self.appliedPolicyGeneration = appliedPolicyGeneration
        self.appliedPolicyVersion = appliedPolicyVersion
        self.freezeReads = freezeReads
        self.maxPendingPackets = maxPendingPackets
        self.maxPendingBytes = maxPendingBytes
        self.pendingPackets = pendingPackets
        self.pendingBytes = pendingBytes
        self.retainedPendingFrames = retainedPendingFrames
        self.retainedPendingBytes = retainedPendingBytes
        self.pendingArrayCapacityFrames = pendingArrayCapacityFrames
        self.pendingArrayCapacityBytes = pendingArrayCapacityBytes
        self.receiveBufferBytes = receiveBufferBytes
        self.inFlightReadCallbacks = inFlightReadCallbacks
        self.frozenReadCallbacks = frozenReadCallbacks
        self.droppedToCore = droppedToCore
        self.droppedToSystem = droppedToSystem
        self.lastApplyResult = lastApplyResult
    }
}

/// The optional receiver surface a Go/libbox bridge may explicitly attach to. It is separate
/// from the required `PlatformInterface`; not implementing it leaves the fallback exactly as
/// before. Policy application is synchronous from the caller's point of view but runs on the
/// bridge's serial queue.
public protocol PacketFlowMemoryControlReceiver: AnyObject {
    func applyPacketFlowMemoryPolicy(_ policy: PacketFlowMemoryPolicy) -> PacketFlowMemoryApplyResult
    func packetFlowMemorySnapshot() -> PacketFlowMemorySnapshot?
    func retirePacketFlowMemoryGeneration(_ generation: UInt64) -> PacketFlowMemoryApplyResult
}

/// The bounded backoff for a resource-pressure syscall (`EWOULDBLOCK`, `ENOBUFS`, `ENOMEM`).
///
/// 1, 2, 4, 8, 16, 32, 64 ms and then a flat 64 ms. Bounded so a permanently blocked descriptor
/// does not create a timer storm, and short enough that an ordinary burst is invisible. Every
/// scheduled retry checks the bridge generation first, so `stop()` makes it a no-op instead of
/// running one more syscall on a closed descriptor.
public struct PacketFlowBackoff {
    public static let baseNanoseconds: UInt64 = 1_000_000
    public static let maximumNanoseconds: UInt64 = 64_000_000
    public static let maximumDoublings = 6

    public init() {}

    public func delayNanoseconds(consecutivePressure: Int) -> UInt64 {
        let doublings = UInt64(min(max(consecutivePressure - 1, 0), Self.maximumDoublings))
        let delay = Self.baseNanoseconds << doublings
        return min(Self.maximumNanoseconds, delay)
    }
}

/// One transfer's classification of a socket errno.
///
/// The table is injected rather than imported so the classification is testable on a host without
/// Darwin. `PacketFlowBridge` builds the production table from the real `EINTR`/`EAGAIN`/... values
/// at compile time; the numbers in `Tests/HakoTunnelTakeover` are Darwin's ABI and are asserted
/// against the documented set.
public struct PacketFlowErrnoTable: Equatable {
    public let eintr: Int32
    public let eagain: Int32
    public let ewouldblock: Int32
    public let enobufs: Int32
    public let enomem: Int32
    public let epipe: Int32
    public let econnreset: Int32
    public let enotconn: Int32
    public let ebadf: Int32
    public let econnrefused: Int32
    public let enotsock: Int32
    public let eshutdown: Int32

    public init(eintr: Int32, eagain: Int32, ewouldblock: Int32, enobufs: Int32, enomem: Int32,
                epipe: Int32, econnreset: Int32, enotconn: Int32, ebadf: Int32,
                econnrefused: Int32, enotsock: Int32, eshutdown: Int32)
    {
        self.eintr = eintr
        self.eagain = eagain
        self.ewouldblock = ewouldblock
        self.enobufs = enobufs
        self.enomem = enomem
        self.epipe = epipe
        self.econnreset = econnreset
        self.enotconn = enotconn
        self.ebadf = ebadf
        self.econnrefused = econnrefused
        self.enotsock = enotsock
        self.eshutdown = eshutdown
    }

    /// A call that was interrupted; retry immediately, it is not a fault.
    public func isInterrupted(_ code: Int32) -> Bool {
        code == eintr
    }

    /// The peer's socket buffer is full. Retry after a backoff; the tunnel stays up.
    public func isWouldBlock(_ code: Int32) -> Bool {
        code == eagain || code == ewouldblock
    }

    /// Kernel buffer exhaustion. Retry after a backoff; the tunnel stays up.
    public func isResourcePressure(_ code: Int32) -> Bool {
        code == enobufs || code == enomem
    }

    /// Retryable without ending the bridge.
    public func isTransient(_ code: Int32) -> Bool {
        isWouldBlock(code) || isResourcePressure(code)
    }

    /// The peer is gone: repeated retries cannot help, so the bridge fails once.
    public func isPeerGone(_ code: Int32) -> Bool {
        code == epipe
            || code == econnreset
            || code == enotconn
            || code == ebadf
            || code == econnrefused
            || code == enotsock
            || code == eshutdown
    }
}

/// "No packet got through for this long, this many times in a row" -> the bridge fails once.
///
/// A transient fault is normal and must not end the tunnel: a full socket buffer clears, a
/// temporary `ENOBUFS` passes. What must not happen is a bridge that keeps counting faults while
/// no packet moves - that is indistinguishable from a dead peer and leaves a tunnel that is
/// connected and carries nothing. The window states when the count means "dead": at least
/// `minimumFaults` faults, the first and the latest at least `limitNanoseconds` apart, with no
/// success in between resetting the streak.
public struct PacketFlowFaultWindow: Equatable {
    public static let defaultLimitNanoseconds: UInt64 = 10_000_000_000
    public static let defaultMinimumFaults: UInt64 = 5

    public let limitNanoseconds: UInt64
    public let minimumFaults: UInt64
    public private(set) var streakStartedAt: UInt64?
    public private(set) var lastFaultAt: UInt64?
    public private(set) var faultsInStreak: UInt64 = 0

    public init(limitNanoseconds: UInt64 = PacketFlowFaultWindow.defaultLimitNanoseconds,
                minimumFaults: UInt64 = PacketFlowFaultWindow.defaultMinimumFaults)
    {
        self.limitNanoseconds = limitNanoseconds
        self.minimumFaults = max(1, minimumFaults)
    }

    public var limitDescription: String {
        limitNanoseconds % 1_000_000_000 == 0
            ? "\(limitNanoseconds / 1_000_000_000) s"
            : "\(limitNanoseconds / 1_000_000) ms"
    }

    /// A packet got through: the streak is over.
    public mutating func recordSuccess() {
        guard streakStartedAt != nil else { return }
        streakStartedAt = nil
        lastFaultAt = nil
        faultsInStreak = 0
    }

    /// Records one fault and answers whether the streak has become a failure.
    ///
    /// A gap longer than the window between two faults starts a new streak: a tunnel that fails
    /// once a minute is not dead, and treating it as dead would cancel a working session.
    public mutating func recordFault(at now: UInt64) -> Bool {
        if let last = lastFaultAt, now > last, now - last > limitNanoseconds {
            streakStartedAt = nil
            faultsInStreak = 0
        }
        let start = streakStartedAt ?? now
        streakStartedAt = start
        lastFaultAt = now
        faultsInStreak &+= 1
        return faultsInStreak >= minimumFaults && now >= start && now - start >= limitNanoseconds
    }
}
