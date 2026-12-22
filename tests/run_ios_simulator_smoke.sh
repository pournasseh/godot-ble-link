#!/usr/bin/env bash
# Real Godot export and native plugin load on an installed iPhone simulator.
# The Bluetooth radio itself is intentionally unsupported in Simulator.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
godot="${GODOT_BIN:-godot}"
work="$(mktemp -d)"
booted_by_us=0
launched_by_us=0
simulator=""
bundle="io.blelink.demo.smoke"
marker="ble_smoke_$(uuidgen | tr A-Z a-z).txt"
cleanup() {
    if [[ "$launched_by_us" == 1 ]]; then xcrun simctl terminate "$simulator" "$bundle" >/dev/null 2>&1 || true; fi
    if [[ "$booted_by_us" == 1 ]]; then xcrun simctl shutdown "$simulator" || true; fi
    if [[ "${BLE_KEEP_SMOKE_FILES:-0}" == 0 ]]; then rm -rf "$work"; else echo "Smoke files: $work"; fi
}
trap cleanup EXIT
mkdir "$work/project" "$work/export"
cp -R "$root/addons" "$root/demo" "$root/project.godot" "$root/icon.svg" "$root/icon.svg.import" "$root/export_presets.cfg" "$work/project/"
python3 - "$work/project" "$marker" <<'PY'
from pathlib import Path
import sys
root=Path(sys.argv[1])
p=root/"export_presets.cfg"
s=p.read_text().replace('application/app_store_team_id=""','application/app_store_team_id="AAAAAAAAAA"\napplication/export_project_only=true')
s=s.replace('application/bundle_identifier="io.blelink.demo"','application/bundle_identifier="io.blelink.demo.smoke"')
p.write_text(s)
p=root/"demo/main.gd"
s=p.read_text()
anchor='\t_say("Bluetooth: %s" % link.get_status())'
assert anchor in s, "Demo startup changed"
s=s.replace(anchor,anchor+'\n\tcall_deferred("_ios_simulator_smoke")',1)
s+='''
func _write_smoke(message: String) -> void:
	var f := FileAccess.open("user://REPLACE_SMOKE_MARKER", FileAccess.WRITE)
	if f:
		f.store_string(message)
		f.close()
	print(message)

func _ios_simulator_smoke() -> void:
	_write_smoke("STAGE start; ios=%s class=%s status=%s" % [OS.has_feature("ios"), ClassDB.class_exists("BleLinkIOS"), link.get_status()])
	if not OS.has_feature("ios") or not ClassDB.class_exists("BleLinkIOS") or link.get_status() != "unsupported":
		_write_smoke("BLE_LINK_IOS_SIMULATOR_SMOKE_FAIL: extension not loaded or unexpected status")
		return
	var observed: Array[String] = []
	link.status_changed.connect(func(status: String): observed.append(status))
	link.prepare()
	for frame in range(60):
		link.poll()
		if not observed.is_empty():
			break
		await get_tree().process_frame
	var key := PackedByteArray()
	key.resize(32)
	if observed.is_empty() or observed[0] != "unsupported" or link.start() or link.start_secure(key):
		_write_smoke("BLE_LINK_IOS_SIMULATOR_SMOKE_FAIL: status=%s" % [observed])
		return
	_write_smoke("BLE_LINK_IOS_SIMULATOR_SMOKE_PASS")
'''.replace("REPLACE_SMOKE_MARKER",sys.argv[2])
p.write_text(s)
PY
"$godot" --headless --path "$work/project" --editor --import > "$work/import.log" 2>&1 || { tail -100 "$work/import.log"; exit 1; }
"$godot" --headless --path "$work/project" --export-debug iOS "$work/export/BLELink.ipa" > "$work/export.log" 2>&1 || { tail -100 "$work/export.log"; exit 1; }
if grep -E '^ERROR:|SCRIPT ERROR:' "$work/import.log" "$work/export.log"; then exit 1; fi
if [[ "${BLE_EXPORT_ONLY:-0}" == 1 ]]; then echo "Smoke project export passed"; exit 0; fi
# Some official Godot templates advertise arm64 simulator support but contain
# only x86_64. Override the engine archive in this scratch export, never the
# installed template. See godotengine/godot#118161.
archive="$work/export/BLELink.xcframework/ios-arm64_x86_64-simulator/libgodot.a"
if [[ -n "${GODOT_IOS_SIMULATOR_LIB:-}" ]]; then
    [[ -f "$GODOT_IOS_SIMULATOR_LIB" ]] || { echo "Custom simulator archive not found"; exit 1; }
    cp "$GODOT_IOS_SIMULATOR_LIB" "$archive"
fi
if ! lipo -archs "$archive" | tr ' ' '\n' | grep -qx "$(uname -m)"; then
    echo "Godot engine template is missing $(uname -m) simulator support. Set GODOT_IOS_SIMULATOR_LIB to a matching custom archive (see plugin/ios/README.md)."
    exit 1
fi
simulator="${IOS_SIMULATOR_UDID:-$(xcrun simctl list devices available -j | python3 -c '
import json,sys
data=json.load(sys.stdin)["devices"]
for runtime,devices in sorted(data.items(),reverse=True):
    if "iOS-" not in runtime: continue
    for d in devices:
        if d["isAvailable"] and d["name"].startswith("iPhone"):
            print(d["udid"]); sys.exit(0)
raise SystemExit("No available iPhone simulator runtime/device")
')}"
[[ -n "$simulator" ]]
state="$(xcrun simctl list devices -j | python3 -c 'import json,sys; print(next(d["state"] for ds in json.load(sys.stdin)["devices"].values() for d in ds if d["udid"]==sys.argv[1]))' "$simulator")"
if [[ "$state" != Booted ]]; then
    xcrun simctl boot "$simulator"
    booted_by_us=1
fi
xcrun simctl bootstatus "$simulator" -b
xcodebuild -project "$work/export/BLELink.xcodeproj" -scheme BLELink -configuration Debug \
    -sdk iphonesimulator -destination "platform=iOS Simulator,id=$simulator" \
    -derivedDataPath "$work/derived" -jobs "${JOBS:-3}" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
    build > "$work/build.log" 2>&1 || { tail -100 "$work/build.log"; exit 1; }
app="$work/derived/Build/Products/Debug-iphonesimulator/BLELink.app"
[[ -d "$app" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Info.plist")" == "$bundle" ]]
xcrun simctl install "$simulator" "$app"
xcrun simctl launch --terminate-running-process "$simulator" "$bundle"
launched_by_us=1
data="$(xcrun simctl get_app_container "$simulator" "$bundle" data)"
# iOS apps don't reliably exit via SceneTree.quit(), and Godot stdout is
# not always delivered to simctl. A run-specific file avoids stale passes.
python3 - "$data" "$marker" <<'PYMARKER'
from pathlib import Path
import sys,time
data,marker=Path(sys.argv[1]),sys.argv[2]
deadline=time.monotonic()+90
last=""
while time.monotonic()<deadline:
    paths=list(data.rglob(marker))
    if paths:
        last=paths[0].read_text(errors="replace")
        if last=="BLE_LINK_IOS_SIMULATOR_SMOKE_PASS":
            print(last); sys.exit(0)
        if last.startswith("BLE_LINK_IOS_SIMULATOR_SMOKE_FAIL:"):
            raise SystemExit(last)
    time.sleep(1)
raise SystemExit("Simulator smoke result timed out: "+(last or "no marker"))
PYMARKER
