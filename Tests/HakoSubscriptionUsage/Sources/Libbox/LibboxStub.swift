// The Libbox surface `Library/Database/Profile+Update.swift` names: the configuration check and the
// two one-shot command calls. The real check runs the kernel's own parser; this one only needs to be
// substitutable, since every test that cares whether validation happened injects its own validator
// and the tests that exercise the real `updateRemoteProfile` path always inject validation too.
//
// The module name must be `Libbox` because that is what the app source imports.

import Foundation

/// Reports success for any content. A test that needs a rejection injects its own validator.
public func checkConfig(_ content: String) throws {
    _ = content
}

/// The two calls `Library/Database/Profile+Update.swift` makes on the client that
/// `CommandTarget.standaloneClient(scope:)` would hand it.
///
/// In the app these are sing-ffi methods on `Libbox.CommandClient`; here they only have to parse so
/// `Profile.tunnelStartedAt()` and `Profile.probeProviderRefresh()` compile. No test reaches them:
/// both paths are always injected (`confirmStartedAt:`, `refreshProviders:`), and the package's
/// `CommandTarget` stub throws before a client exists.
public final class CommandClient {
    public init() {}

    public func getStartedAt() throws -> Int64 {
        0
    }

    public func refreshRemoteProviders(_ tags: String, _ timeoutMilliseconds: Int64) throws -> String {
        _ = tags
        _ = timeoutMilliseconds
        return "{}"
    }
}
