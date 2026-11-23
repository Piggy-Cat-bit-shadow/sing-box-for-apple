#!/usr/bin/env bash
# Run the node-result display derivation tests.
#
# Links the app's own `URLTestResult.swift` into the package, then runs it. Both steps are here
# rather than in the manifest because SwiftPM cannot express "compile this file from four
# directories up", and a copy of the file under test would stop testing the file that ships.
#
# Needs a Swift toolchain and nothing else: the derivation imports Foundation only, so it builds and
# runs on Linux and Windows as well as on macOS.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

"$root/scripts/link-test-sources.sh"
cd "$root/Tests/URLTestDisplay"
exec swift test "$@"
