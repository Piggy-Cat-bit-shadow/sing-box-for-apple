#!/usr/bin/env bash
# Run the Hako TUN takeover policy tests: the tunnel-failure takeover rule (HK-P1-03, including the
# rebuild re-arm of HK-P1-03-R2), the PacketFlow fallback's frame/queue/backoff/errno policy
# (HK-P1-04), and the start-options persistence rule (HK-P2-03).
#
# Links the app's own `TunnelFailureTakeover.swift` and `PacketFlowPolicy.swift` into the package,
# then runs it. Both steps are here rather than in the Package manifest because SwiftPM cannot
# express "compile this file from three directories up", and a copy of the file under test would
# stop testing the file that ships.
#
# Needs a Swift toolchain and nothing else: the package has no Apple framework, NetworkExtension
# or Libbox dependency, so it builds and runs on any host Swift supports.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

"$root/scripts/link-test-sources.sh"
cd "$root/Tests/HakoTunnelTakeover"
exec swift test "$@"
