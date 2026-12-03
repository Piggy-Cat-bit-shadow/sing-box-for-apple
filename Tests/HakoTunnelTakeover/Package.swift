// swift-tools-version:5.7
import PackageDescription

// The tunnel-failure takeover rule (HK-P1-03), the PacketFlow frame/budget policy (HK-P1-04), and the
// start-options persistence rule that keeps Debug acceptance switches out of a later start (HK-P2-03).
//
// Why this package exists: both decisions are pure value types with no NetworkExtension, no
// Darwin and no Libbox import, which is exactly why they can be driven on a host. The failure
// matrix the audit asks for - one abnormal exit, duplicate and concurrent reports, silence during
// an active stop, rejection of an old session, and a fresh report after a restart - is the
// `TunnelFailureTakeover` rule. The frame format, queue budget, backoff and errno classification
// the PacketFlow bridge applies are `PacketFlowFrame` / `PacketFlowBudget` / `PacketFlowBackoff` /
// `PacketFlowErrnoTable` / `PacketFlowFaultWindow`.
//
// `Sources/Policy/*.swift` are **symlinks** to `Library/Network/*.swift` (placed by
// `scripts/link-test-sources.sh`), so this tests the files that ship rather than copies.
//
// What is deliberately not here: the Darwin adapter (`PacketFlowBridge`) and the provider wiring
// (`ExtensionProvider`, `ExtensionPlatformInterface`) import NetworkExtension/Darwin/Libbox and
// cannot be built away from an Apple toolchain. They are covered by `swiftc -parse` locally and
// by `xcodebuild` on macOS, and the contract they implement is the one asserted here.
let package = Package(
    name: "HakoTunnelTakeover",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "Policy", path: "Sources/Policy"),
        .testTarget(name: "TunnelTakeoverTests", dependencies: ["Policy"], path: "Tests/TunnelTakeoverTests"),
    ]
)
