# BLE Link architecture — V2 refactored source checkpoint

The addon provides Open Mode and optional Android-only Secure Mode through the same two-device API. Kotlin files use the `io.blelink.godot` package; directories express ownership within one Gradle module. The prebuilt AAR and GDScript are distributed together. Android singleton methods dispatch dynamically; GDScript checks the singleton rather than relying on `Object.has_method` for the secure entry point.

```text
Godot: BleLink / BleMultiplayerPeer (start / start_secure)
       | Android                         | desktop
       v                                 v
BleLinkPlugin (bridge)            BleLinkLoopback (TCP)
       |                                 [separate emulator]
       v
SessionController ----> SessionState
       |      |----> SessionSecurity (optional, pure JVM)
       |      |----> PeerDiscovery
       |      |----> PermissionManager / BluetoothLifecycle (platform)
       v
ReliableChannel --> FrameCodec / MessageAssembler
       |         --> SessionSecurity (seal/open, ACK MAC)
       |         --> GattOperationQueue
       |         --> Scheduler <--- HandlerScheduler
       v
FrameTransport <--- BleCentral / BlePeripheral
```

PermissionManager is constructed by the Godot facade and supplied to the controller through narrow functions. The protocol core does not import Android or Godot types. `FrameTransport` is the asynchronous submit port and `Scheduler` is the serialized, non-inline timer port. The controller adapts frame completion and receive callbacks to the reliable channel. Android-specific BLE discovery, connection and subscription procedures remain in their adapters; `GattOperationQueue` serializes characteristic-frame submissions, not every Android GATT setup operation. TCP loopback remains a separate GDScript transport with its existing contract; it does not use the Kotlin protocol core.

## Source layout

```text
io/blelink/godot/
  BleLinkPlugin.kt                 # Godot bridge and engine lifecycle
  BleConstants.kt                  # Shared constants and characteristic UUIDs
  session/
    SessionController.kt           # Admission, election, session orchestration, event queue
    SessionState.kt                # Explicit state transitions, atomic snapshot
  protocol/
    FrameCodec.kt                  # Wire framing and encoder
    MessageAssembler.kt            # Receive validation and assembly
    ReliableChannel.kt             # ACK, timeouts, retry, reservation release
  security/
    SessionSecurity.kt             # PSK authentication, HKDF, AES-GCM, ACK authentication
  transport/
    FrameTransport.kt              # Frame submission and timer contracts
    GattOperationQueue.kt          # Single-flight frame queue
    BleCentral.kt                  # Client GATT ownership
    BlePeripheral.kt               # Server GATT ownership
  discovery/
    PeerDiscovery.kt               # Scan and advertising ownership
  platform/
    PermissionManager.kt           # Android permissions, status and settings UI
    BluetoothLifecycle.kt          # Bluetooth power and permission monitoring
    HandlerScheduler.kt            # Android timer adapter
```

## State and ownership

`IDLE -> SEARCHING -> CONNECTING -> HANDSHAKING -> CONNECTED`. A failed central attempt may return from handshaking to connecting, then to searching after exhausting attempts. Reset closes resources and returns to IDLE. The controller owns state transitions; other components send callbacks rather than mutating session state. One handler serializes Android transport callbacks. The native event/admission queues retain their existing lock and bounded capacities. The Godot bridge only converts events into Dictionary values and delegates the existing eight public methods plus startSecure. GDScript adds start_secure without changing start, ownership or peer targeting. Desktop stays open-only.

Central and peripheral resources each have their own generation fence. Scan/advertising use callback identity. The reliable channel independently fences delayed timers; the controller retains public epoch checks for start/stop and message admission. ACKs can bypass queued data, remain FIFO among themselves, and cannot displace an in-flight frame. An ACK releases the matching reserved payload bytes only once. Ambiguous GATT failure terminates the session instead of replaying a possibly delivered frame.

## Security boundary and exclusions

The controller owns one optional SessionSecurity per attempt and supplies it to ReliableChannel. Secure mode completes a four-message PSK handshake before admitting CONNECTED and protects the data and ACK paths. Open mode uses the framing in [PROTOCOL.md](PROTOCOL.md). Secure mode is not a standardized authenticated key exchange and requires independent review; see SECURITY.md and SECURE-PROTOCOL.md. No PIN mode, automatic reconnect or native desktop BLE is provided. Experimental foreground iOS Open Mode uses a separate CoreBluetooth adapter (see plugin/ios) with the same GDScript event and framed-message contracts. Secure Mode remains Android-only. Desktop fault injection at the real Godot backend remains a separate task.

## Verification

Run the standalone Kotlin tests and both Godot headless scripts listed in [README.md](README.md#automated-tests). The Kotlin suites exercise the codec, assembly, queue, reliability, state and security paths without Android dependencies. Desktop emulation tests use a separate TCP backend. Rebuild the AAR after native source changes and use [DEVICE-TEST.md](DEVICE-TEST.md) for physical Bluetooth checks.

The reliable channel retains payload cursors and one pending data frame rather than allocating all fragments. ACK priority cannot replace a rejected retry head. SessionEventQueue reserves terminal slots and never evicts an admitted ordinary message to make room. The central adapter gates setup callbacks by phase. SessionController owns lifecycle and admission. These contracts are exercised by the focused JVM tests.

## iOS

The addon installs an iOS-only descriptor and static arm64 extension during export. The GDScript backend is created lazily on iOS, with single-owner semantics. CoreBluetooth callbacks, event admission, queue reservations and protocol state run on one serial queue. The pure C++ OpenChannel handles framing, ACKs and deadlines independently of Apple's APIs. Cross-platform discovery recognizes the versioned short local-name token; advertising info travels in the greeting. Device qualification is separate from compilation and protocol tests.
