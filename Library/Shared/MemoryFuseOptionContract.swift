import Foundation

/// Legacy start-option key from v0.1.73's removed recovery-token design. It is retained only so
/// old snapshots are filtered before they can enter effective configuration or be persisted again.
/// Nothing reads, creates, validates or authorizes with this value.
public enum MemoryFuseOptionContract {
    public static let legacyRecoveryOptionKey = "memoryFuseRecoveryToken"
}
