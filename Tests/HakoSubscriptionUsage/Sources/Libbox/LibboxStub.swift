// The one symbol `Library/Database/Profile+Update.swift` takes from Libbox: the configuration
// check. The real one runs the kernel's own parser; this one only needs to be substitutable, since
// every test that cares whether validation happened injects its own validator and the tests that
// exercise the real `updateRemoteProfile` path always inject validation too.
//
// The module name must be `Libbox` because that is what the app source imports.

import Foundation

/// Reports success for any content. A test that needs a rejection injects its own validator.
public func LibboxCheckConfig(_ content: String, _ error: NSErrorPointer) {
    _ = content
    error?.pointee = nil
}

/// The two calls `Library/Database/Profile+Update.swift` makes on the client that
/// `CommandTarget.standaloneClient(scope:)` would hand it.
///
/// In the app these are gomobile methods on `LibboxCommandClient`; here they only have to parse so
/// `Profile.tunnelStartedAt()` and `Profile.probeProviderRefresh()` compile. No test reaches them:
/// both paths are always injected (`confirmStartedAt:`, `refreshProviders:`), and the package's
/// `CommandTarget` stub throws before a client exists.
public final class LibboxCommandClient {
    public init() {}

    public func getStartedAt(_ value: inout Int64) throws {
        value = 0
    }

    public func refreshRemoteProviders(_ body: String, timeoutMilliseconds: Int32) throws -> LibboxBox {
        _ = body
        _ = timeoutMilliseconds
        return LibboxBox()
    }
}

/// The daemon's provider-refresh answer, of which only the raw JSON payload is read.
public final class LibboxBox {
    public let value: String

    public init(value: String = "{}") {
        self.value = value
    }
}
