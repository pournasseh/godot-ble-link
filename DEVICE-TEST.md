# Device qualification — Windows / Android

RC1 includes full source and a matching prebuilt AAR, but no APK. Use the bundled scripts and binary together. The completed smoke-test scope is described in [README.md](README.md#demo-and-device-testing); the table below is the broader qualification plan.

## 1. Build

Extract the ZIP to a new folder. Open PowerShell in `godot-ble-link/` (the folder containing `project.godot`). Install JDK 17, Android SDK Platform 36 and Build Tools 35.0.0, and set `JAVA_HOME` and `ANDROID_HOME` (or configure `plugin/local.properties`). Rebuilding the AAR is optional when using the supplied binary. A first native build requires internet to resolve Gradle and Maven dependencies.

```powershell
cd plugin
.\gradlew.bat --no-daemon :ble_link:copyToAddon
if ($LASTEXITCODE -ne 0) { throw 'Native build failed; do not export with an old AAR.' }
cd ..
Get-Item addons\ble_link\bin\ble_link.aar
Get-FileHash addons\ble_link\bin\ble_link.aar -Algorithm SHA256
```

On Linux/macOS: `cd plugin && ./gradlew --no-daemon :ble_link:copyToAddon`.

Expected result: `BUILD SUCCESSFUL` and a newly built `addons/ble_link/bin/ble_link.aar`. If it fails, send the full Gradle error and tool versions; do not replace the AAR from an older package.

## 2. Godot

Use Godot 4.7 stable and matching Android export templates for the first baseline. Configure Android SDK/JDK in Editor Settings. Import `project.godot`, enable BLE Link in Project Settings > Plugins (already enabled in the demo), install Android Build Template, and verify the Android export preset uses Gradle Build. Export a debug APK; the preset currently targets arm64. Install the exact same APK on both devices. On the PC, the demo can run two instances without Bluetooth; Secure Mode intentionally cannot be used in desktop emulation.

Optional headless checks from project root (set `$godot` to your actual executable):

```powershell
$godot = 'godot' # Or your installed Godot console executable.
& $godot --headless --path . --editor --import
& $godot --headless --path . --script res://tests/loopback_test.gd
& $godot --headless --path . --script res://tests/hardening_test.gd
```

All commands must complete without script errors; both test scripts must return exit code 0. On Linux, `GODOT_BIN=/path/to/godot bash tests/run_godot_tests.sh`.

## 3. Test on two phones

Keep both apps foregrounded. Turn Wi-Fi/mobile data off (Bluetooth must remain on). On Android 11 and earlier, location may need to be enabled for discovery. Accept the Nearby Devices permission where applicable. Use fresh sessions for each scenario. Use only one device to press Use RPC; this is a demo mode switch, not a synchronized two-party UI negotiation. Stop and restart before changing modes or running raw-message tests again.

| ID | Action | Expected outcome |
|---|---|---|
| D01 | Open Mode, Host on A, Join on B, select A | Both connected, opposite roles |
| D02 | Stop; start AUTO on both | One host, one client, no manual pairing |
| D03 | Ping 10 times each direction | Replies; record round-trip measurements |
| D04 | Send 200 KB A→B and B→A, then both concurrently | Both report intact payload and sender receives result |
| D05 | Use RPC on one side; tap on both | Both counters increment |
| D06 | Stop on one side during an idle session | Both return to idle, reason logged |
| D07 | Stop during bulk transfer | No crash; remote eventually detects disconnect; explicit restart works |
| D08 | Repeat stop/start 20 times | No stale messages, no duplicate peer assignment, no crash |
| D09 | Switch Bluetooth off during connection and turn back on | Explicit loss, then new session works after prepare |
| D10 | Deny Nearby Devices permission, then grant it | Clear failure/status, no crash, normal connection after grant |
| D11 | Move out of range; return and restart manually | Old session ends; new session works; no automatic replay |
| D12 | Secure Mode on both with the same random key | Both report Secure Mode, repeat D03–D05 |
| D13 | Secure Mode on both with different random keys | Authentication fails or connection times out; neither exchanges data |
| D14 | Secure Mode on A, Open Mode on B (both role directions) | No successful two-way connection or protected data exchange; no fallback |
| D15 | Three phones attempt to join a host; keep a paired accessory in use | Only one claimed peer; unrelated accessory is not deliberately disconnected |
| D16 | Repeat secure sessions with the same key | All new sessions authenticate; no leftover messages |

For D12/D13, generate a **temporary random test key** in PowerShell and enter the same 64-character hexadecimal string privately in the demo's masked field on both phones. For D13 generate a different key on one phone. Do not share or log real application keys; discard temporary test keys. The demo retains the field for repeat testing until cleared or the app exits.

```powershell
$key = New-Object byte[] 32
$rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
$rng.GetBytes($key)
$rng.Dispose()
[BitConverter]::ToString($key).Replace('-', '')
```

An Open endpoint may transiently report connection in adversarial mismatch scenarios; the Secure endpoint must never authenticate an Open peer or silently downgrade. Any discrepancy in honest mixed-mode D14 should be reported.

## 4. Report an issue

Include phone models, Android and Godot versions, the AAR SHA-256, relevant test IDs, timings and exact reason codes. For failures, provide reproduction steps and narrowly scoped, sanitized application logcat output. Keep raw logs outside the repository and release ZIP. Never publish PSKs, Bluetooth addresses, personal identifiers or signing credentials.

This plan gathers device evidence. It does not replace independent security review or certify compliance, and the RC1 smoke checks do not imply that every scenario above has passed.

## iOS Open Mode qualification (pending physical devices)

- Two iPhones/iPads: permission granted/denied, Bluetooth off/on, manual HOST/JOIN in both directions, AUTO, peer info after greeting.
- Current Android AAR and iOS: HOST/JOIN in both directions, mixed AUTO including missing or truncated local name, 22-byte greeting, empty messages, simultaneous 200 KB transfers and RPC.
- Both directions: idle stop, background, radio loss, 20 stop/start cycles, queue saturation and no cross-session replay. Verify host-side disconnect timing and event queue admission.
- iOS rejects Secure Mode without falling back; Android-to-Android Secure Mode is unchanged.
- Record OS, devices and failures without addresses or secret material. Do not mark the candidate qualified until these are run.
