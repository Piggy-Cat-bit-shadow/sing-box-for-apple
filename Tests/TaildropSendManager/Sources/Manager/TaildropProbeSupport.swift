import Foundation

public struct TaildropSendFile: Sendable {
    var sentBytes: Int64 = 0
    var completed = false
    init(_ url: URL, name: String) throws {}
    func close() {}
}
extension URL {
    func withSecurityScopedAccess<T>(_ body: () throws -> T) rethrows -> T { try body() }
}
public final class TaildropSendSession: @unchecked Sendable {
    private let lock = NSLock()
    private var closes = 0
    private var finish: (@Sendable (String?) -> Void)?
    public let release = DispatchSemaphore(value: 0)
    public nonisolated(unsafe) static var current = TaildropSendSession()
    public var hasEntered: Bool { lock.lock(); defer { lock.unlock() }; return finish != nil }
    public var closeCount: Int { lock.lock(); defer { lock.unlock() }; return closes }
    public func close() { lock.lock(); closes += 1; lock.unlock() }
    public func reportFinish(_ message: String = "server rejected file") { lock.lock(); let report = finish; lock.unlock(); report?(message) }
    public static func start(
        endpointTag: String, peerStableID: String, files: [TaildropSendFile],
        onProgress: @escaping @Sendable (Int32, Int64) -> Void,
        onFileCompleted: @escaping @Sendable (Int32, Int64) -> Void,
        onFinish: @escaping @Sendable (String?) -> Void
    ) throws -> TaildropSendSession {
        let candidate = current
        candidate.lock.lock(); candidate.finish = onFinish; candidate.lock.unlock()
        guard candidate.release.wait(timeout: .now() + 5) == .success else {
            throw NSError(domain: "probe timeout", code: 1)
        }
        return candidate
    }
}
