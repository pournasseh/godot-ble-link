# iOS Open Mode transport (experimental)

The Objective-C++ adapter uses CoreBluetooth and a Godot GDExtension compiled against the 4.6 API (also intended for the project's 4.7 editor/runtime). It uses the same service/characteristic UUIDs, Open Mode v2 frames, and Godot event dictionaries as Android. No custom Godot engine build is required for physical iOS devices.

## Build the addon library on macOS

Install Xcode with iOS support, Python and SCons 4.9.1. The prebuilt device and simulator XCFramework in the addon is generated from these sources. The binding is MIT-licensed; see the bundled GODOT-CPP-LICENSE.md.

```sh
binding_dir="$(mktemp -d)/godot-cpp"
git clone https://github.com/godotengine/godot-cpp.git "$binding_dir"
git -C "$binding_dir" checkout 7d69bf214ce5f4bd2a75ce9047f606bdd536e679
GODOT_CPP_DIR="$binding_dir" bash plugin/ios/build.sh
bash tests/run_ios_protocol_tests.sh
```

Keep the dependency checkout outside the Godot project. The minimal build profile keeps the static archive small. The addon exports the static XCFramework (arm64 device and arm64/x86_64 simulator slices) and a runtime descriptor only in iOS builds; Android and desktop do not attempt to load it.

## Export and test
1. Enable the BLE Link editor plugin; install matching Godot iOS export templates.
2. Select the provided **iOS** preset. Set your own bundle identifier and Apple development team ID (in Godot or the generated Xcode project); configure signing in Xcode. For source inspection use Project Files Only.
3. Build and install on two physical iPhones/iPads (iOS/iPadOS 15+). Simulator can launch the demo, load the native extension and verify that Bluetooth is safely reported as unsupported; it cannot qualify CoreBluetooth radio behavior. Allow Bluetooth permission, keep both apps active, use the same unique service UUID.
4. First verify explicit HOST/JOIN, then AUTO. Test iOS↔Android with the matching updated Android AAR (or use Android HOST and iOS JOIN with an older V2 AAR). Do not use an iOS device for Secure Mode.

CoreBluetooth allows only service UUIDs and the local name when advertising. iOS therefore publishes a versioned short election token in the local name, not the user info; the full info still arrives in the normal greeting. Apple may omit/truncate local names, so AUTO and Android discovery of iOS hosts depend on the name being delivered. Use explicit iOS JOIN with an Android HOST or another iOS host if discovery is unreliable. iOS JOIN may show “Nearby player” until the greeting. No background transport, forced peripheral-side disconnect, Secure Mode, Simulator BLE radio, or App Store qualification is claimed.

CoreBluetooth's peripheral API exposes indication queue admission, not a radio-delivery callback. The wire ACK still gates the message reservation; a failed/ambiguous transfer ends the session rather than replaying. Foreground-only lifecycle deliberately closes active sessions when the app goes to background. Remote peripheral-side departure is observed through unsubscribe, service invalidation or transport error/timeout; its timing needs device qualification.

## Simulator smoke test

With matching iOS export templates and an installed iPhone simulator runtime, run `GODOT_BIN=/Applications/Godot.app/Contents/MacOS/Godot bash tests/run_ios_simulator_smoke.sh`. The script copies the demo into scratch, exports an unsigned Xcode project, builds/installs a separate test bundle and checks that the real native class loads, reports unsupported Bluetooth, emits the status signal and refuses to start. Set `IOS_SIMULATOR_UDID` if you want to select a specific available simulator. The original source and app bundle are not modified. The optional GitHub qualification workflow_dispatch job can run this on a hosted Mac; regular push builds do not download all export templates for this test.

### Apple Silicon simulator templates

If Xcode fails to link the simulator app because the stock Godot engine template is Intel-only despite advertising arm64, see [Godot issue #118161](https://github.com/godotengine/godot/issues/118161). This is an engine-template issue, not the BLE XCFramework. Build the matching Godot stable source tag (for the installed editor version) in a separate checkout:

```sh
scons platform=ios target=template_debug ios_simulator=yes arch=arm64 optimize=none debug_symbols=no -j3
```

Pass the resulting `bin/libgodot.ios.template_debug.arm64.simulator.a` to the smoke script without changing the installed export templates:

```sh
GODOT_IOS_SIMULATOR_LIB=/path/to/libgodot.ios.template_debug.arm64.simulator.a \
GODOT_BIN=/Applications/Godot.app/Contents/MacOS/Godot bash tests/run_ios_simulator_smoke.sh
```

The smoke app writes a unique pass/fail file to its simulator sandbox because console capture and programmatic exit are not reliable on iOS. A passing result checks the real native class, status event and refusal to start Open and Secure Mode, but does not verify real Bluetooth connectivity.
