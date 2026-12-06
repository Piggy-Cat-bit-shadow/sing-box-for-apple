#if JAILBREAK
    import Foundation

    public enum JailbreakHelperManager {
        public enum Status: Equatable {
            case running(version: String)
            /// The helper is alive but is not the build this app ships.
            ///
            /// `getVersion()` reports the *installed* helper's bundle version. Treating any answer
            /// as "Running" hid a half-finished upgrade: the app talks to an old helper whose XPC
            /// selectors or package-install rules may not match this build. The two versions are
            /// compared here, next to the call, so every consumer sees the mismatch.
            case updateRequired(installed: String, bundled: String)
            case notRunning
        }

        public static var bundledVersion: String {
            Bundle.main.version
        }

        public static func status() -> Status {
            if let version = try? ShellHelperClient.shared.getVersion() {
                if version == bundledVersion {
                    return .running(version: version)
                }
                return .updateRequired(installed: version, bundled: bundledVersion)
            }
            return .notRunning
        }
    }
#endif
