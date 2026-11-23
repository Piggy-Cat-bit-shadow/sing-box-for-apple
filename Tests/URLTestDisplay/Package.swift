// swift-tools-version:5.7
import PackageDescription

// The node result's display derivation tests.
//
// Why this package exists: every delay surface - the group cards, both Hako pages, both pickers,
// the macOS menu and the dot grids - now reads one value instead of comparing `urlTestDelay > 0`.
// The three states that value has to tell apart are the whole feature: never tested (delay 0,
// time 0), a genuine failure (delay 0 and a completion time) and a success (a positive delay and a
// time). The colour thresholds moved into the same value, so the tests pin them too.
//
// So the file that decides is compiled here: `Sources/Display/URLTestResult.swift` is a
// **symlink** to `Library/Network/URLTestResult.swift` (placed by `scripts/link-test-sources.sh`),
// so this tests the file that ships rather than a copy.
//
// What is deliberately not here: the views and the macOS menu. They need SwiftUI, AppKit and a
// device, and all they add is the mapping from a `URLTestResult.Tone` to a palette entry. That
// mapping has no decision in it beyond the colour the design already used for a slow node.
let package = Package(
    name: "URLTestDisplay",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "Display", path: "Sources/Display"),
        .testTarget(name: "URLTestDisplayTests", dependencies: ["Display"], path: "Tests/URLTestDisplayTests"),
    ]
)
