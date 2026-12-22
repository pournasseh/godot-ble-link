#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
src="$root/plugin/ble_link/src/main/java/io/blelink/godot"
kotlinc "$src/BleConstants.kt" "$src"/protocol/*.kt "$src/discovery/DiscoveryBeacon.kt" "$src"/security/*.kt "$src/transport/FrameTransport.kt" "$src/transport/GattOperationQueue.kt" "$src/session/SessionState.kt" "$src/session/SessionEventQueue.kt" "$root"/tests/kotlin/*.kt -include-runtime -d "$tmp/tests.jar"
java -jar "$tmp/tests.jar"
