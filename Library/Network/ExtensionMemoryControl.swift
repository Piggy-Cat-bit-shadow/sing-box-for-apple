import Foundation

/// Optional receiver conformance. It is intentionally not part of the required PlatformInterface:
/// older Libbox builds and a build without the generated wrapper keep the existing fallback.
/// The Go owner explicitly discovers this optional capability and supplies its generation/version.
extension ExtensionPlatformInterface: PacketFlowMemoryControlReceiver {
    @discardableResult
    public func applyPacketFlowMemoryPolicy(_ policy: PacketFlowMemoryPolicy) -> PacketFlowMemoryApplyResult {
        tunnel.updatePacketFlowMemoryPolicy(policy)
    }

    public func packetFlowMemorySnapshot() -> PacketFlowMemorySnapshot? {
        tunnel.packetFlowMemorySnapshot()
    }

    @discardableResult
    public func retirePacketFlowMemoryGeneration(_ generation: UInt64) -> PacketFlowMemoryApplyResult {
        tunnel.retirePacketFlowMemoryGeneration(generation)
    }
}
