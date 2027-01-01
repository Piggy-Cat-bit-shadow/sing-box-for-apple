import Foundation

enum ExtensionStartOptions {
    static let snapshotFileName = "start_options.plist"

    /// The start options that exist only for Debug acceptance and must never be inherited by a
    /// later start.
    ///
    /// They are read from the explicit options of one `startTunnel` call, removed before the
    /// options are stored or written to the snapshot, and therefore absent from the snapshot a
    /// later option-less start reads. A one-off injection or forced fallback cannot turn into the
    /// next start's behaviour (HK-P2-03).
    static let debugOnlyKeys: Set<String> = [
        "forcePacketFlowFallback",
        "injectTunnelFailureAfterSeconds",
    ]

    /// Never inherited, reloaded, encoded or persisted. The recovery key is a removed v0.1.73
    /// design; filtering it is compatibility hygiene only and it has no consumer or authority.
    static let transientOnlyKeys = debugOnlyKeys.union([MemoryFuseOptionContract.legacyRecoveryOptionKey])

    /// The two Debug acceptance values carried by one start-options dictionary.
    struct DebugOptions: Equatable {
        var forcePacketFlowFallback = false
        var injectTunnelFailureAfterSeconds: Double = 0
    }

    static func encode(_ options: [String: NSObject]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: withoutDebugOptions(options), format: .binary, options: 0)
    }

    static func decode(_ data: Data) throws -> [String: NSObject] {
        let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let options = plist as? [String: NSObject] else {
            throw NSError(domain: "ExtensionStartOptions", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Invalid start options payload",
            ])
        }
        return options
    }

    /// The Debug acceptance values this dictionary carries.
    ///
    /// The conversion is pure and lives here, next to the keys, so the "what is a Debug start
    /// option" decision has one home; the provider only decides when to call it.
    static func debugOptions(in options: [String: NSObject]) -> DebugOptions {
        DebugOptions(
            forcePacketFlowFallback: (options["forcePacketFlowFallback"] as? NSNumber)?.boolValue ?? false,
            injectTunnelFailureAfterSeconds: (options["injectTunnelFailureAfterSeconds"] as? NSNumber)?.doubleValue ?? 0
        )
    }

    /// The Debug values carried by THIS call's explicit options only.
    ///
    /// A persisted snapshot is never a source for them: it is written without the keys, and a
    /// snapshot from an older build that still contains one is scrubbed by `resolve` before any
    /// value could be read. This is the only entry point the provider uses to arm them.
    static func explicitDebugOptions(_ explicit: [String: NSObject]?) -> DebugOptions {
        debugOptions(in: explicit ?? [:])
    }

    /// Resolves the start options exactly the way the provider does.
    ///
    /// Explicit options win; the persisted snapshot fills the rest. Both inputs are stripped of
    /// the transient/recovery keys **before** the merge, so an old snapshot cannot reintroduce a
    /// key that this call did not pass. The provider reads the Debug values with
    /// `explicitDebugOptions(_:)`; `resolve` never returns them.
    static func resolve(explicit: [String: NSObject]?, persisted: [String: NSObject]?) -> [String: NSObject] {
        let explicitOptions = withoutDebugOptions(explicit ?? [:])
        let persistedOptions = withoutDebugOptions(persisted ?? [:])
        guard explicitOptions["configContent"] == nil else {
            return explicitOptions
        }
        return persistedOptions.merging(explicitOptions) { _, new in new }
    }

    /// The options without Debug-only or one-time recovery keys. `encode` applies the same filter
    /// as a final guard even if a caller forgets to sanitize before persistence.
    ///
    /// Used on the way in (explicit start options), on the way through (a reload request) and on
    /// the way out (the persisted snapshot), so an older snapshot that still contains a key is
    /// scrubbed the first time it is read and re-written. Returns the value unchanged when there
    /// is nothing to strip.
    static func withoutDebugOptions(_ options: [String: NSObject]) -> [String: NSObject] {
        guard !transientOnlyKeys.isDisjoint(with: options.keys) else {
            return options
        }
        var filtered = options
        for key in transientOnlyKeys {
            filtered.removeValue(forKey: key)
        }
        return filtered
    }
}
