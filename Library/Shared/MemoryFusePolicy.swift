import Foundation
import Dispatch

#if canImport(Darwin)
    import Darwin
#endif

/// iOS-only memory-fuse policy shared by the packet tunnel and the containing app.
///
/// The Go core owns the physical-footprint threshold and the decision to report a fuse.
/// This Swift layer owns the platform half: an independent optional reporter adapter, the
/// immediate terminal gate, the fixed error shown by NetworkExtension, and a conservative
/// cross-process protection record consulted before persisted start options are read.
public enum MemoryFusePolicy {
    /// Release switch for the iOS-only fuse. The App recovery/notification adapter and the
    /// generation-bound Go FFI reporter are the integration landed with this switch.
    public static let consumerIntegrationEnabled = true
    public static let errorDomain = "JiejieBox.MemoryFuse"
    public static let errorCode = 1
    public static let recoveryOptionKey = MemoryFuseOptionContract.recoveryOptionKey
    public static let recordFileName = "memory_fuse_protection.json"
    public static let lockFileName = "memory_fuse_protection.lock"
    public static let recoveryTokenLifetime: TimeInterval = 5 * 60

    public static let localizedDescription =
        "JiejieBox stopped the VPN tunnel to protect your device from excessive memory use. Open JiejieBox and choose Reconnect manually to try again."

    /// Fixed NSError contract consumed by NetworkExtension and shown in system settings.
    public static func terminalError() -> NSError {
        NSError(domain: errorDomain, code: errorCode, userInfo: [
            NSLocalizedDescriptionKey: localizedDescription,
        ])
    }
}

public struct MemoryFuseProtectionRecord: Codable, Equatable, Sendable {
    public static let currentSchema = 1
    public var schema: Int = MemoryFuseProtectionRecord.currentSchema
    /// True from a successful extension arming until a confirmed normal stop or one-time recovery.
    public var protectionActive: Bool
    /// True once a fuse fired (or the store could not durably classify the end state). Only the
    /// containing app's one-time manual-connect token may clear this condition.
    public var manualRecoveryRequired: Bool
    public var sessionID: String
    public var armedAtMilliseconds: UInt64
    public var fuseEventID: String?
    public var fuseSessionID: String?
    public var fuseGeneration: Int64?
    public var fuseFootprintBytes: UInt64?
    public var fuseAtMilliseconds: UInt64?
    public var pendingRecoveryToken: String?
    public var pendingRecoveryExpiresAtMilliseconds: UInt64?
}

public enum MemoryFuseStartAuthorization: Equatable, Sendable {
    /// No protection record existed. Arm a new conservative record before reading configuration.
    case armedFreshSession(String)
    /// A protected/fused record was cleared by the containing app's one-time explicit token,
    /// followed by a fresh armed session. The returned prior fuse event is retained for app UI.
    case recoveredByManualToken(sessionID: String, fuseEventID: String?)
}

public enum MemoryFuseStoreError: Error, Equatable, LocalizedError {
    case corruptRecord
    case ioFailure
    case notProtected

    public var errorDescription: String? {
        switch self {
        case .corruptRecord: return "The memory-fuse protection record is unreadable; automatic starts remain blocked."
        case .ioFailure: return "The memory-fuse protection record could not be read or written."
        case .notProtected: return "No protected memory-fuse record exists for manual recovery."
        }
    }
}

/// Durable record in the App Group. The extension arms before configuration is loaded and marks
/// the record terminal on fuse. Only `consumeManualRecoveryToken` clears a protected/fused record.
/// Missing initial state is the only state that allows an unauthenticated automatic start.
public final class MemoryFuseProtectionStore: @unchecked Sendable {
    private let directory: URL
    private let fileManager: FileManager
    private let localLock = NSLock()
    private let now: () -> UInt64
    private let confirmedSharedContainer: Bool

    public init(directory: URL = FilePath.sharedDirectory,
                fileManager: FileManager = .default,
                now: @escaping () -> UInt64 = { UInt64(Date().timeIntervalSince1970 * 1000) },
                confirmedSharedContainer: Bool? = nil)
    {
        self.directory = directory
        self.fileManager = fileManager
        self.now = now
        let usesDefaultDirectory = directory.standardizedFileURL == FilePath.sharedDirectory.standardizedFileURL
        // Only the default sharedDirectory can inherit the App Group confirmation. Any injected or
        // fallback directory must explicitly be declared a safe fixture; otherwise it fails closed.
        self.confirmedSharedContainer = confirmedSharedContainer
            ?? (usesDefaultDirectory && FilePath.hasConfirmedSharedContainer)
    }

    private var fileURL: URL { directory.appendingPathComponent(MemoryFusePolicy.recordFileName) }
    private var lockURL: URL { directory.appendingPathComponent(MemoryFusePolicy.lockFileName) }
    /// A terminal fuse may never wait indefinitely for an App-side lock holder. The normal write
    /// completes in well under this bound; a contended write returns promptly and is retried off
    /// the cancel path so the hard disconnect still proceeds. The 50 ms budget bounds local and
    /// file lock acquisition together; synchronous JSON read/write filesystem latency is separate
    /// and has no real-time bound. Callers can keep Files open while locked after first unlock,
    /// so the protection class permits that access mode.
    private static let terminalRecordLockTimeout: TimeInterval = 0.05

    private func withLock<T>(timeout: TimeInterval? = nil, _ body: () throws -> T) throws -> T {
        let localDeadline: Date? = timeout.map { Date().addingTimeInterval(max(0, $0)) }
        if let localDeadline {
            guard localLock.lock(before: localDeadline) else { throw MemoryFuseStoreError.ioFailure }
        } else {
            localLock.lock()
        }
        defer { localLock.unlock() }
        guard confirmedSharedContainer else { throw MemoryFuseStoreError.ioFailure }
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        #if canImport(Darwin)
            let fd = open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
            guard fd >= 0 else { throw MemoryFuseStoreError.ioFailure }
            var locked = false
            defer {
                if locked { _ = flock(fd, LOCK_UN) }
                _ = close(fd)
            }
            if let localDeadline {
                let remaining = localDeadline.timeIntervalSinceNow
                guard remaining > 0 else { throw MemoryFuseStoreError.ioFailure }
                let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, remaining) * 1_000_000_000)
                while true {
                    // Every retry, including EINTR, is bounded by the same lock-wait
                    // deadline. Filesystem I/O below is accounted separately and is
                    // not covered by this 50 ms lock-acquisition budget.
                    guard DispatchTime.now().uptimeNanoseconds < deadline else {
                        throw MemoryFuseStoreError.ioFailure
                    }
                    if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                        locked = true
                        break
                    }
                    if errno == EINTR || errno == EWOULDBLOCK || errno == EAGAIN {
                        usleep(1_000)
                        continue
                    }
                    throw MemoryFuseStoreError.ioFailure
                }
            } else {
                while flock(fd, LOCK_EX) != 0 {
                    if errno != EINTR { throw MemoryFuseStoreError.ioFailure }
                }
                locked = true
            }
        #endif
        return try body()
    }

    /// nil means the shared directory was successfully enumerated and the record is truly absent.
    /// Any listing/read/decoding failure is a hard failure, never a first-start allow.
    private func readRecord() throws -> MemoryFuseProtectionRecord? {
        let names: [String]
        do {
            names = try fileManager.contentsOfDirectory(atPath: directory.path)
        } catch {
            throw MemoryFuseStoreError.ioFailure
        }
        guard names.contains(MemoryFusePolicy.recordFileName) else { return nil }
        do {
            let data = try Data(contentsOf: fileURL)
            let record = try JSONDecoder().decode(MemoryFuseProtectionRecord.self, from: data)
            guard record.schema == MemoryFuseProtectionRecord.currentSchema,
                  !record.sessionID.isEmpty
            else { throw MemoryFuseStoreError.corruptRecord }
            return record
        } catch let error as MemoryFuseStoreError {
            throw error
        } catch {
            throw MemoryFuseStoreError.corruptRecord
        }
    }

    private func writeRecord(_ record: MemoryFuseProtectionRecord) throws {
        do {
            let data = try JSONEncoder().encode(record)
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            throw MemoryFuseStoreError.ioFailure
        }
    }

    public func read() throws -> MemoryFuseProtectionRecord? {
        try withLock { try readRecord() }
    }

    /// Extension start gate. Must be called before reading persisted configuration or creating
    /// any kernel. A missing record is a first install/start and is immediately armed. Every
    /// existing active or fused record requires the exact, unexpired one-time token in the
    /// explicit options of THIS start; option presence alone is never authorization.
    public func authorizeExtensionStart(explicitOptions: [String: NSObject]?) throws -> MemoryFuseStartAuthorization {
        try withLock {
            let current = try readRecord()
            if let current, current.protectionActive || current.manualRecoveryRequired {
                guard let tokenValue = explicitOptions?[MemoryFusePolicy.recoveryOptionKey] as? NSString,
                      case let token = String(tokenValue), !token.isEmpty,
                      let expected = current.pendingRecoveryToken,
                      let expires = current.pendingRecoveryExpiresAtMilliseconds,
                      now() <= expires,
                      Self.constantTimeEqual(token, expected)
                else {
                    throw MemoryFusePolicy.terminalError()
                }
                let newSession = UUID().uuidString
                let priorEvent = current.fuseEventID
                let next = MemoryFuseProtectionRecord(
                    protectionActive: true,
                    manualRecoveryRequired: false,
                    sessionID: newSession,
                    armedAtMilliseconds: now(),
                    fuseEventID: priorEvent
                )
                try writeRecord(next)
                return .recoveredByManualToken(sessionID: newSession, fuseEventID: priorEvent)
            }
            let session = UUID().uuidString
            let next = MemoryFuseProtectionRecord(
                protectionActive: true,
                manualRecoveryRequired: false,
                sessionID: session,
                armedAtMilliseconds: now()
            )
            try writeRecord(next)
            return .armedFreshSession(session)
        }
    }

    /// Containing-app recovery preparation. Does not clear protection; only the extension's
    /// consumption of this short-lived value can do that. Existing token is replaced.
    @discardableResult
    public func prepareManualRecoveryToken() throws -> (token: String, expiresAtMilliseconds: UInt64) {
        try withLock {
            guard var record = try readRecord(),
                  record.protectionActive || record.manualRecoveryRequired
            else { throw MemoryFuseStoreError.notProtected }
            let token = Self.randomToken()
            let expires = now() + UInt64(MemoryFusePolicy.recoveryTokenLifetime * 1000)
            record.pendingRecoveryToken = token
            record.pendingRecoveryExpiresAtMilliseconds = expires
            try writeRecord(record)
            return (token, expires)
        }
    }

    /// Called by the extension exactly once when the allocated terminal error wins. It never
    /// clears protection. Existing armed protection is left intact even if metadata write fails.
    /// Returns the durable event ID only after the record is on disk; the terminal cancel must
    /// happen after this write so the App cannot observe an armed record without its fuse cause.
    @discardableResult
    public func recordTerminalFuse(sessionID: String, generation: Int64, footprintBytes: UInt64) -> String? {
        do {
            return try withLock(timeout: Self.terminalRecordLockTimeout) {
                guard var record = try readRecord(), record.sessionID == sessionID else { return nil }
                let event = UUID().uuidString
                record.protectionActive = true
                record.manualRecoveryRequired = true
                record.fuseEventID = event
                record.fuseSessionID = sessionID
                record.fuseGeneration = generation
                record.fuseFootprintBytes = footprintBytes
                record.fuseAtMilliseconds = now()
                record.pendingRecoveryToken = nil
                record.pendingRecoveryExpiresAtMilliseconds = nil
                try writeRecord(record)
                return event
            }
        } catch {
            return nil
        }
    }

    /// Confirmed normal end only. A fused, replaced-session, missing, or unreadable record is not
    /// cleared; ambiguity remains fail-closed and needs an explicit main-app recovery token.
    @discardableResult
    public func confirmConfirmedNormalStop(sessionID: String) -> Bool {
        do {
            return try withLock {
                guard var record = try readRecord(),
                      record.protectionActive,
                      !record.manualRecoveryRequired,
                      record.sessionID == sessionID
                else { return false }
                record.protectionActive = false
                record.pendingRecoveryToken = nil
                record.pendingRecoveryExpiresAtMilliseconds = nil
                try writeRecord(record)
                return true
            }
        } catch {
            return false
        }
    }

    public func removeRecordForTestsAndExplicitReset() throws {
        try withLock {
            if fileManager.fileExists(atPath: fileURL.path) {
                try fileManager.removeItem(at: fileURL)
            }
        }
    }

    private static func randomToken() -> String {
        var rng = SystemRandomNumberGenerator()
        var bytes = [UInt8](repeating: 0, count: 32)
        for index in bytes.indices { bytes[index] = UInt8.random(in: .min ... .max, using: &rng) }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8), b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var difference: UInt8 = 0
        for index in a.indices { difference |= a[index] ^ b[index] }
        return difference == 0
    }
}

/// Optional platform-side reporter contract matching libbox `IOSMemoryFuseReporter` REV5.
/// Gomobile's generated lowercase witnesses are `bindIOSMemoryFuseGeneration(_:)` (zero unbinds)
/// and `reportIOSMemoryFuse(_:_:)`. It is deliberately distinct from the TUN-failure reporter and
/// never uses a string reason. Only the generated conformance in ExtensionProvider exposes it to
/// libbox; the pure host harness uses a same-shape mock protocol.
public final class MemoryFuseReporter: @unchecked Sendable {
    public typealias BindSink = (_ session: UInt64, _ generation: Int64) -> Void
    public typealias ReportSink = (_ session: UInt64, _ generation: Int64, _ footprintBytes: UInt64) -> Bool
    private let bindSink: BindSink
    private let sink: ReportSink
    public let session: UInt64

    public init(session: UInt64, bindSink: @escaping BindSink, sink: @escaping ReportSink) {
        self.session = session
        self.bindSink = bindSink
        self.sink = sink
    }

    /// Unified Swift/Go contract: before the new Go Service samples, the bridge must bind the
    /// single published tunnel generation that the Go wrapper snapshotted. Zero unbinds while a
    /// replacement is being prepared. This is a distinct lifecycle callback, not Report data.
    public func bindIOSMemoryFuseGeneration(_ generation: Int64) {
        bindSink(session, generation)
    }

    /// Fixed numeric callback. It performs no logging, snapshot, allocation beyond the closure
    /// call, or notification authorization; the provider gate below owns the one terminal call.
    /// REV6/r227 unified delivery: true acknowledges a terminal event accepted into the host gate;
    /// false tells Go that a rejected callback must retain its one event for an explicit
    /// reannouncement of the same published tunnel. Apply itself never suspends this reporter;
    /// replacement/stop never retries the old event.
    public func reportIOSMemoryFuse(_ generation: Int64, _ footprintBytes: Int64) -> Bool {
        sink(session, generation, footprintBytes > 0 ? UInt64(footprintBytes) : 0)
    }
}

/// Atomic stop-entry identity. The owner is the in-process gate session; the durable identity is
/// the App-Group protection record ID. Late asynchronous cleanup must carry both.
public struct MemoryFuseStopClaim: Equatable, Sendable {
    public let session: UInt64
    public let protectionSessionID: String?
    public let fuseWon: Bool
}

/// Atomic terminal winner identity captured under the same lock as the fuse decision. The handler
/// uses these values without rereading mutable gate/provider state after cancellation.
public struct MemoryFuseTerminalClaim: Equatable, Sendable {
    public let session: UInt64
    public let protectionSessionID: String?
    public let generation: Int64
    public let footprintBytes: UInt64
    public let cancelEstablishedTunnel: Bool
}

/// Independent immediate fuse gate. Unlike the TUN failure gate it never defers through apply:
/// an accepted fuse is terminal immediately. Session, stop ordering, replaced generation and
/// duplicate reports are serialized under one lock; the caller performs NE operations outside it.
public final class MemoryFuseTerminalGate: @unchecked Sendable {
    public enum Decision: Equatable, Sendable {
        case terminal
        case dropStaleSession
        case dropStaleGeneration
        case dropUnboundGeneration
        case dropStopping
        case dropDuplicate
        case dropInvalidFootprint
    }

    private let lock = NSLock()
    private var session: UInt64 = 0
    private var generation: Int64?
    private var stopping = true
    private var fused = false
    private var startPublished = false
    private var terminalFootprintBytes: UInt64?
    private var protectionSessionID: String?

    public init() {}

    public func beginSession() -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        session &+= 1
        generation = nil
        stopping = false
        fused = false
        startPublished = false
        terminalFootprintBytes = nil
        protectionSessionID = nil
        return session
    }

    public func setProtectionSessionID(_ identifier: String, session expected: UInt64) {
        lock.lock(); defer { lock.unlock() }
        guard expected == session, !stopping else { return }
        protectionSessionID = identifier
    }

    /// A replacement begins before the Go service publishes the next generation. The old number
    /// is invalid immediately. Reports stay rejected until Go explicitly binds the new expected
    /// number; a report never teaches this gate which generation is fresh.
    @discardableResult
    public func beginGenerationReplacement(session expected: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard expected == session, !stopping, !fused else { return false }
        generation = nil
        return true
    }

    /// Called by the generated bridge's BindIOSMemoryFuseGeneration callback before sampling.
    /// Zero is the explicit unbind/arming-in-progress sentinel.
    @discardableResult
    public func bindExpectedGeneration(session expected: UInt64, generation newGeneration: Int64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard expected == session, !stopping else { return false }
        if newGeneration <= 0 {
            generation = nil
            return true
        }
        guard !fused else { return false }
        generation = newGeneration
        return true
    }

    public func invalidateGeneration(session expected: UInt64) {
        _ = bindExpectedGeneration(session: expected, generation: 0)
    }

    public func isFused(session expected: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return expected == session && fused
    }

    /// Acknowledges a retry of the one event this exact terminal claim already accepted. It does
    /// not emit again; it only lets Go consume its pending copy instead of retrying forever.
    public func acknowledgesTerminal(session reportedSession: UInt64, generation reportedGeneration: Int64,
                                     footprintBytes: UInt64) -> Bool
    {
        lock.lock(); defer { lock.unlock() }
        guard reportedSession == session, fused, footprintBytes > 0,
              generation == reportedGeneration, let terminalFootprintBytes
        else { return false }
        return footprintBytes == terminalFootprintBytes
    }

    /// Atomically captures the owning gate session and durable protection ID at stop entry.
    /// A stop from an old session cannot stop or clean up a newer session. `fuseWon` prevents a
    /// later normal-stop confirmation from clearing protection that a terminal fuse already won.
    @discardableResult
    public func beginStop(session expected: UInt64) -> MemoryFuseStopClaim? {
        lock.lock(); defer { lock.unlock() }
        guard expected == session else { return nil }
        stopping = true
        startPublished = false
        return MemoryFuseStopClaim(session: session, protectionSessionID: protectionSessionID, fuseWon: fused)
    }

    /// Identity-matched cleanup after asynchronous teardown. Old-session cleanup cannot clear the
    /// new session's captured ID.
    @discardableResult
    public func finishStop(_ claim: MemoryFuseStopClaim) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard claim.session == session, claim.protectionSessionID == protectionSessionID else {
            return false
        }
        protectionSessionID = nil
        return true
    }

    public func decide(session reportedSession: UInt64, generation reportedGeneration: Int64,
                       footprintBytes: UInt64) -> Decision
    {
        lock.lock(); defer { lock.unlock() }
        guard reportedSession == session else { return .dropStaleSession }
        if fused { return .dropDuplicate }
        if stopping { return .dropStopping }
        if footprintBytes == 0 { return .dropInvalidFootprint }
        guard let generation else { return .dropUnboundGeneration }
        if generation != reportedGeneration { return .dropStaleGeneration }
        fused = true
        terminalFootprintBytes = footprintBytes
        return .terminal
    }

    /// The production terminal path. One locked operation validates the report and captures the
    /// session, durable protection ID, generation, footprint and established-cancel decision.
    /// Setting `stopping` makes the fuse win final: a later normal stop cannot clear protection.
    public func claimTerminal(session reportedSession: UInt64, generation reportedGeneration: Int64,
                              footprintBytes: UInt64) -> MemoryFuseTerminalClaim?
    {
        lock.lock(); defer { lock.unlock() }
        guard reportedSession == session, !stopping, !fused, footprintBytes > 0,
              let generation, generation == reportedGeneration
        else { return nil }
        let cancelEstablishedTunnel = startPublished
        fused = true
        stopping = true
        startPublished = false
        terminalFootprintBytes = footprintBytes
        return MemoryFuseTerminalClaim(
            session: reportedSession,
            protectionSessionID: protectionSessionID,
            generation: reportedGeneration,
            footprintBytes: footprintBytes,
            cancelEstablishedTunnel: cancelEstablishedTunnel
        )
    }

    /// Marks the start as established before its success is returned. If a fuse already won,
    /// this fails and the caller throws the same fixed error instead of announcing readiness.
    public func markStartPublished(session expected: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard expected == session, !stopping, !fused else { return false }
        startPublished = true
        return true
    }

}
