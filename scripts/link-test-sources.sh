#!/usr/bin/env bash
# Point the SwiftPM test packages at the app's own sources.
#
# The tests must compile the files that ship, not copies of them - a copy silently stops testing
# anything the moment the original changes. SwiftPM resolves symlinks to regular files, so the
# package targets can name real filenames while the content lives in `Library/`.
#
# Two packages, and the reason each exists:
#
#   HakoSubscriptionUsage   the subscription metadata chain: the header parser, the pure arithmetic,
#                           the refresh decision, the applier order, and the profile record's
#                           storage contract against a GRDB stub.
#   HakoScreenState         the device-axis policy: which fact a notify value maps to, what a failed
#                           read means, whether a repeat is an edge, what a snapshot may publish, and
#                           whether a callback may publish after `cancel()` returned. The file that
#                           decides is platform-neutral - Dispatch and Foundation only - precisely so
#                           this can be tested away from a device.
#
# Run this before `swift test` (or let the run-*-tests.sh scripts do both). Re-running is harmless.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/.." && pwd)"
package="$root/Tests/HakoSubscriptionUsage"
screen_state_package="$root/Tests/HakoScreenState"
startup_package="$root/Tests/HakoInterfaceStartup"
command_package="$root/Tests/HakoCommandSubscription"
contract_package="$root/Tests/HakoConfigurationOwnership"
diagnostics_package="$root/Tests/HakoDiagnosticsCost"
display_package="$root/Tests/URLTestDisplay"
takeover_package="$root/Tests/HakoTunnelTakeover"

core=(
    "Library/Network/SubscriptionInfo.swift"
    "Library/Shared/BlockingIO.swift"
    "Library/Network/RemoteProfileFetcher.swift"
    "Library/Database/RemoteProfileUpdatePolicy.swift"
    "Library/Database/RemoteRefreshOutcome.swift"
    "Library/Database/RemoteRefreshApplier.swift"
    "Library/Database/RemoteProviderRefreshReport.swift"
    "Library/Database/RemoteProfileUpdateReport.swift"
    "Library/Database/ConfigurationDocuments.swift"
    # Pure group-action state: latency-test generation/counts and expansion-request identity.
    "Library/Network/GroupActionState.swift"
    # The ownership contract. `RemoteRefreshApplier` is compiled into the subscription-usage tests
    # and names these types, so they are linked here as well as into the contract package below.
    "Library/Network/CommandScope.swift"
    "Library/Network/ExtensionApplyReceipt.swift"
    # Both files above call `ExtensionSessionBinding.receiptMatches`. The link is committed today
    # (it was the first half of making this package build), but naming it here is what lets a clean
    # clone rebuild the package even if that link is ever lost.
    "Library/Network/ExtensionSessionBinding.swift"
    "Library/Network/PlatformSettingsRevision.swift"
    "Library/Database/ProfileUpdateOwnership.swift"
    # The provider-probe attribution rule: which daemon instance a refresh may still be credited to.
    # `RemoteProviderRefreshTests` is the test, and it lives in the Core target, so the rule links
    # into Core rather than into the profile package.
    "Library/Database/ProviderTargetGuard.swift"
)
profile=(
    "Library/Database/Profile.swift"
    "Library/Database/Profile+Hashable.swift"
    "Library/Database/Profile+RW.swift"
    "Library/Database/Profile+Update.swift"
    # `Profile+Update.swift` commits a body through `ProfileBodyStore`; without it the file that
    # ships cannot be compiled into the package, and a stub would be a second implementation of
    # what the tests are checking. Foundation-only, so it links like the profile record does.
    "Library/Database/ProfileBodyStore.swift"
)
policy=(
    "Library/Network/ScreenStateObserver.swift"
    "Library/Network/TaildropSendPump.swift"
    "Library/Network/ConnectionListState.swift"
)
#: The interface-monitor startup policy: the bound on the first path update, and the generation that
#: decides whether a callback still owns the monitor. Foundation only, so it compiles into its own
#: package - see `Tests/HakoInterfaceStartup/Package.swift` for why the adapter is not here.
startup=(
    "Library/Network/InterfaceMonitorStartup.swift"
)
#: The command client's subscription-recovery policy: whether a subscription is still wanted when a
#: connection ends on its own, whether the connection is parked for the background, and how many
#: times one loss may be recovered from. Foundation only, so it compiles into its own package - see
#: `Tests/HakoCommandSubscription/Package.swift` for why the client itself is not here.
command=(
    "Library/Network/CommandSubscriptionRecovery.swift"
)
#: The configuration-ownership contract: which daemon a local profile may be shown to, what the
#: extension's apply receipt proves, when an update still owns the body it wrote, and whether a
#: platform-settings change needs a rebuild. All four are Foundation-only value types, so they
#: compile into their own package - see `Tests/HakoConfigurationOwnership/Package.swift`.
#: The diagnostics path's default cost: what one hang report may capture, how many report-archive
#: rounds a foreground return may start, and what the log window retains. All three are Foundation
#: value types, so they compile into their own package - see `Tests/HakoDiagnosticsCost/Package.swift`.
diagnostics=(
    "Library/Shared/HangCapturePolicy.swift"
    "Library/Shared/ReportRefreshGate.swift"
    "Library/Network/LogHistory.swift"
    "Library/Network/LogPublication.swift"
)
#: The node result's display derivation: the three states the delay/time pair carries (never
#: tested, timeout, success) and the one latency colour decision every surface now reads.
#: Foundation only, so it compiles into its own package - see
#: `Tests/URLTestDisplay/Package.swift` for why the views are not here.
display=(
    "Library/Network/URLTestResult.swift"
)
#: The Hako TUN takeover rules: what a core tunnel-failure report may do to the current service
#: (HK-P1-03), the PacketFlow fallback's frame format, queue budget, bounded backoff and errno
#: classification (HK-P1-04), and the start-options rule that keeps Debug acceptance switches out
#: of a later start (HK-P2-03). All are Foundation-only value types, so they compile into their own
#: package - see `Tests/HakoTunnelTakeover/Package.swift` for why the Darwin pumps are not here.
takeover=(
    "Library/Network/TunnelFailureTakeover.swift"
    "Library/Network/PacketFlowPolicy.swift"
    "Library/Network/ExtensionStartOptions.swift"
    "Library/Network/ProviderStartGate.swift"
    # The pure-Foundation contract and current-session fuse gate now both compile into Policy.
    # MemoryFusePolicy has no FilePath, NetworkExtension, or UserNotifications dependency.
    "Library/Shared/MemoryFuseOptionContract.swift"
    "Library/Shared/MemoryFusePolicy.swift"
)
contract=(
    "Library/Network/CommandScope.swift"
    "Library/Network/ExtensionApplyReceipt.swift"
    "Library/Network/ExtensionSessionBinding.swift"
    "Library/Network/SelectionOrdering.swift"
    "Library/Network/PlatformSettingsRevision.swift"
    "Library/Database/ProfileUpdateOwnership.swift"
    "Library/Database/ProfileBodyStore.swift"
    "Library/Database/RemoteProfileUpdateReport.swift"
    "Library/Database/RemoteProviderRefreshReport.swift"
    "Library/Database/ConfigurationDocuments.swift"
    "Library/Database/RemoteRefreshApplier.swift"
    "Library/Database/RemoteRefreshOutcome.swift"
    "Library/Network/SubscriptionInfo.swift"
)

# Relative targets, so the checkout stays where it is put: a link recorded against an absolute
# path would break as soon as the repository is cloned somewhere else.
link() {
    local source="$1" destination="$2"
    if [ ! -f "$root/$source" ]; then
        echo "missing source: $source" >&2
        exit 1
    fi
    local directory
    directory="$(dirname "$destination")"
    mkdir -p "$directory"
    ln -sfn "$(python3 -c "import os,sys; print(os.path.relpath(sys.argv[1], sys.argv[2]))" "$root/$source" "$directory")" "$destination"
}

for source in "${core[@]}"; do
    link "$source" "$package/Sources/Core/$(basename "$source")"
done
for source in "${profile[@]}"; do
    link "$source" "$package/Sources/Profile/$(basename "$source")"
done
for source in "${policy[@]}"; do
    link "$source" "$screen_state_package/Sources/Policy/$(basename "$source")"
done
for source in "${startup[@]}"; do
    link "$source" "$startup_package/Sources/Policy/$(basename "$source")"
done
for source in "${command[@]}"; do
    link "$source" "$command_package/Sources/Policy/$(basename "$source")"
done
for source in "${contract[@]}"; do
    link "$source" "$contract_package/Sources/Contract/$(basename "$source")"
done
for source in "${diagnostics[@]}"; do
    link "$source" "$diagnostics_package/Sources/Policy/$(basename "$source")"
done
for source in "${display[@]}"; do
    link "$source" "$display_package/Sources/Display/$(basename "$source")"
done
for source in "${takeover[@]}"; do
    link "$source" "$takeover_package/Sources/Policy/$(basename "$source")"
done

echo "linked ${#core[@]} core, ${#profile[@]} profile, ${#policy[@]} screen-state policy, ${#startup[@]} interface-startup policy, ${#command[@]} command-subscription policy, ${#contract[@]} configuration-ownership, ${#diagnostics[@]} diagnostics-cost, ${#display[@]} URL-test display and ${#takeover[@]} tunnel-takeover source(s) into the test packages"
