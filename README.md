![Godot BLE Link — Bluetooth Multiplayer for Godot 4 on Android](thumbnail.jpg)

# BLE Link

**0.1.0 — RC1** · Godot 4.7 · Android + experimental iOS · MIT

Connect two phones over Bluetooth Low Energy without pairing, Wi-Fi, internet or a server. Send ordered whole messages, or use Godot RPCs through `BleMultiplayerPeer`. Desktop TCP emulation lets you develop with two instances on one computer.

This candidate includes the Kotlin and Objective-C++ sources, the Android AAR, an experimental iOS device/simulator XCFramework, the Godot addon, a demo and automated tests. The addon version is **0.1.0**; RC1 identifies this candidate package.

## Install in your game

1. Copy the complete `addons/ble_link` directory into your Godot project, including `bin/ble_link.aar` and `LICENSE`.
2. Enable **BLE Link** in **Project Settings → Plugins**.
3. Install the matching Android build template from **Project → Install Android Build Template**.
4. Configure the Android SDK/JDK in Godot's Editor Settings. Enable **Gradle Build → Use Gradle Build** in the Android export preset, then export to both phones.

The included AAR is ready to use; compiling the native source is optional. The plugin contributes its Android permissions automatically. Do not add Bluetooth permissions again in the export preset. Keep the addon scripts and AAR together when updating both phones.

Android 7.0 / API 24 or newer is required. At least one phone must support BLE advertising/peripheral mode. An experimental foreground iOS Open Mode backend and iOS export preset are available (arm64, iOS 15+). Native desktop Bluetooth is not implemented. See [iOS setup and limitations](plugin/ios/README.md).

## Export to iOS (experimental)

Copy the complete addon including the iOS XCFramework and descriptor template; enable BLE Link. Install matching Godot iOS export templates, select the iOS preset, then set the bundle identifier and Apple development team. Export to Xcode to sign and test on physical devices. The plugin adds CoreBluetooth and the Bluetooth permission message automatically.

Use Open Mode only. HOST/JOIN and AUTO are implemented; iOS advertisements cannot contain the same metadata as Android, and AUTO relies on a short best-effort local name. The full peer info is available after the connection. For detailed setup, cross-platform discovery and qualification limits, see [plugin/ios/README.md](plugin/ios/README.md).

## Send messages

```gdscript
extends Node

var link := BleLink.new()

func _ready() -> void:
    # Replace this with a UUID unique to your game before distributing it.
    link.service_uuid = "1bcc5f39-9169-487a-a668-502985b7f232"
    add_child(link)
    link.connected.connect(_on_connected)
    link.message_received.connect(func(data: PackedByteArray):
        print(data.get_string_from_utf8()))
    link.disconnected.connect(func(reason: String): print("Disconnected: ", reason))
    link.failed.connect(func(reason: String): print("Connection failed: ", reason))

func find_friend() -> void:
    if link.get_status() != "ready":
        link.prepare()
        if await link.status_changed != "ready":
            return
    link.start(BleLink.Mode.AUTO, "Player".to_utf8_buffer())

func _on_connected(_is_host: bool, _peer_info: PackedByteArray) -> void:
    if not link.send("Hello!".to_utf8_buffer()):
        print("Message refused: disconnected or queue full")
```

Generate your own service UUID with `python -c "import uuid; print(uuid.uuid4())"`. It separates games during discovery; it does not authenticate players. Advertised `info` is public and limited to 22 bytes. Validate incoming game messages before applying them.

`send()` returns local queue admission, not delivery. A transport ACK confirms admission to the remote transport queue, not gameplay execution or persistence. Handle a false return and the `failed` / `disconnected` signals. Disconnecting ends that session; restart explicitly and decide in your game how to recover. Never blindly replay an action whose delivery is uncertain.

## Connection modes

| Mode | Behavior |
|---|---|
| `AUTO` | Both phones search and advertise when supported; the link chooses roles and a recently seen strong signal. |
| `HOST` | Advertises and waits for a joining phone. |
| `JOIN` | Scans and emits `peer_found(peer_id, info, rssi)`; call `connect_to(peer_id)` for the chosen peer. |

Signal strength and advertised names are not identity checks. One Android process can own one active `BleLink`; each link supports two devices.

`get_status()` reports `ready`, `unsupported`, `busy`, `permission_needed`, `bluetooth_off` or `location_off`. `prepare()` requests the missing permissions and Bluetooth availability, then emits `status_changed`; a refusal may report `permission_denied`. On Android 12+ this uses Nearby Devices. On Android 11 and earlier, scanning needs location permission and the system Location setting. `open_settings("app")`, `open_settings("bluetooth")` and `open_settings("location")` open the relevant system page.

Signals: `status_changed(status)`, `state_changed(state)`, `peer_found(peer_id, info, rssi)`, `connected(is_host, peer_info)`, `message_received(data)`, `disconnected(reason)` and `failed(reason)`. States are `IDLE`, `SEARCHING`, `CONNECTING` and `CONNECTED`. See [Error handling](ERROR-CODES.md).

## Godot RPCs

Once connected, attach one adapter:

```gdscript
multiplayer.multiplayer_peer = BleMultiplayerPeer.new(link)
```

The host is peer 1 and the guest peer 2. All transfer modes share the ordered transport and effective channel 0. An adapter belongs to one session. Do not attach multiple adapters or mix raw messages with RPC traffic in that session. Queue backpressure maps to `ERR_BUSY`.

## Optional Secure Mode

Open Mode (`start`) is unauthenticated. Android-only `start_secure(shared_key, mode, info)` enables experimental authentication and encryption using the same privately shared, random 32-byte key on both phones. Call it after `prepare()` reports ready and wait for `connected`. Generating a different key independently on each phone does not work. There is no built-in key distribution or automatic fallback to Open Mode. iOS and desktop emulation do not support Secure Mode; calls to start_secure return false on those backends.

Read [Security](SECURITY.md) before using this option. It has not received an independent security audit; a successful phone smoke test does not establish a stable security guarantee. Do not embed a universal key, use a PIN, or log keys.

## Demo and device testing

Open the root `project.godot`. The demo offers AUTO, Host/Join, ping, an integrity-checked 200 KB transfer, RPC taps and the optional Secure Mode key field. Export the Android preset to both phones using a matching Godot Android build template. For desktop development, run two demo instances; set `desktop_emulation = false` to disable the TCP backend.

RC1 smoke checks used a OnePlus 10T (Android 15) and Galaxy A30 (Android 11): Open Mode Host/Join and AUTO, bidirectional and simultaneous bulk transfers, RPC, and 20 stop/start cycles. Secure Mode connected with a shared key and rejected mismatched keys after the Android bridge dispatch fix. This covers those two phones, not a complete device matrix or every failure scenario. See the remaining [device checks](DEVICE-TEST.md).

Measured small-message round trips were roughly 0.17–0.36 seconds. A 200 KB transfer took approximately 47–48 seconds (about 4.2 KB/s) on this pair with the current connection policy. Results vary by device and environment. BLE suits turn-based/event-driven play; large ordered transfers delay later messages. Do not assume per-frame action-game bandwidth. Messages are bounded to 1 MiB, and queues are bounded; see the [wire contract](PROTOCOL.md) and source constants for exact limits.

The experimental Bluetooth manufacturer identifier `0xFFFF` remains in discovery. Production Bluetooth SIG identifier compliance is unresolved; RC1 is a candidate for evaluation, not a claim of production qualification.

## Build from source

Native build requirements: JDK 17, Android SDK platform 36 / Build Tools 35.0.0, and network access for the pinned Gradle/Maven dependencies. Set `JAVA_HOME` and `ANDROID_HOME`, or configure your own untracked `plugin/local.properties`.

```powershell
cd plugin
.\gradlew.bat --no-daemon :ble_link:copyToAddon
```

On Linux/macOS: `cd plugin && bash gradlew --no-daemon :ble_link:copyToAddon`. The task replaces `addons/ble_link/bin/ble_link.aar`. [Architecture](ARCHITECTURE.md) describes the source owners; [Contributing](CONTRIBUTING.md) describes verification.

## Automated tests

With Bash, JDK 17, Kotlin 2.1.21 (`kotlinc` on PATH) and Godot 4.7:

```sh
bash tests/run_protocol_tests.sh
bash tests/run_godot_tests.sh
```

On Windows, run the Godot checks directly in PowerShell:

```powershell
godot --headless --path . --editor --import
godot --headless --path . --script res://tests/loopback_test.gd
godot --headless --path . --script res://tests/hardening_test.gd
```

Desktop tests exercise message order, a large message, RPC, admission limits and restart. They use TCP emulation and do not replace physical BLE testing. The included GitHub Actions workflow is a template for running the automated checks after you publish the repository; it has not been executed remotely for this package.

## License

MIT. Preserve the root [LICENSE](LICENSE) and `addons/ble_link/LICENSE` when redistributing the addon.
