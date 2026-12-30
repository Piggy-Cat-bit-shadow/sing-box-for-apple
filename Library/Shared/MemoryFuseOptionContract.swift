import Foundation

/// Pure-Foundation option names shared by the extension's start gate and start-options resolver.
/// This deliberately has no dependency on `MemoryFusePolicy` or `FilePath`, so the existing SwiftPM
/// Policy target can compile `ExtensionStartOptions.swift` with the same single source of truth.
public enum MemoryFuseOptionContract {
    public static let recoveryOptionKey = "memoryFuseRecoveryToken"
}
