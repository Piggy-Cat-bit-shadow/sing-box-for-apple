import Core
import Foundation
import GRDB
import Libbox

// The three app symbols `Library/Database/Profile+Update.swift` names that the package cannot
// supply by linking a file: its database singleton, the one-row `StoredMetadataTimestamps` read
// that goes through it, and `CommandTarget`.
//
// None of them is reachable from a test. `refreshRemoteProfile` always receives an injected
// `persist:` (so `ProfileManager.update` never runs) and `storedMetadataTimestamps()` is called
// with `try?`, which discards the "no database" error below. The command-target paths are only
// defaults for `confirmStartedAt:`/`refreshProviders:`, and every test injects both.
//
// They throw rather than answer with nil because a test that accidentally lands here must fail
// loudly: a silent "no timestamps" would be indistinguishable from a stored NULL and would make a
// freshness assertion pass for the wrong reason.

/// A database or tunnel the test package does not have.
public struct UnavailableInTestPackage: LocalizedError {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? {
        message
    }
}

/// `Library/Database/Database.swift`'s singleton, reduced to the read entry
/// `Profile.storedMetadataTimestamps()` uses. Declaring it in this module shadows GRDB's own
/// `Database` exactly as the app's `enum Database` does.
public enum Database {
    public struct Writer {
        public func read<T>(_ body: (GRDB.Database) throws -> T) async throws -> T {
            _ = body
            throw UnavailableInTestPackage("the test package has no profile database")
        }
    }

    public static var sharedWriter: Writer {
        Writer()
    }
}

/// The one-row fetch `Profile.storedMetadataTimestamps()` performs.
///
/// The app gets this from `extension StoredMetadataTimestamps: FetchableRecord` in
/// `Library/Database/ProfileManager.swift`, which the package does not compile: `ProfileManager` is
/// stubbed. The signature is the real one's for the arguments this file passes; the body has no
/// database to read, so it reports the same unavailable error as the reader above.
public extension StoredMetadataTimestamps {
    static func fetchOne(
        _ db: GRDB.Database,
        sql: String,
        arguments: [Int64]
    ) throws -> StoredMetadataTimestamps? {
        _ = db
        _ = sql
        _ = arguments
        throw UnavailableInTestPackage("the test package has no profile database")
    }
}

/// `Library/Network/CommandTarget.swift`, reduced to the one entry `Profile+Update.swift` calls.
///
/// The real type keeps a per-session remote server and a Libbox client; none of that has meaning
/// without a daemon, and the two call sites (`tunnelStartedAt()`, `probeProviderRefresh()`) are
/// defaults the tests replace. It always throws, so those defaults can never be mistaken for a
/// working tunnel.
public enum CommandTarget {
    public static func standaloneClient(scope: CommandScope) throws -> Libbox.CommandClient {
        _ = scope
        throw UnavailableInTestPackage("the test package has no tunnel to ask for a command client")
    }
}
