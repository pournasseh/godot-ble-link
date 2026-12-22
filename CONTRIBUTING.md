# Contributing

Keep the plugin small and maintain the raw BleLink API and two-device scope. Describe the observed issue, Godot version, Android API level, phone models and reproduction steps. Include tests for protocol or state changes. Run `tests/run_protocol_tests.sh`, rebuild the Android AAR with the Gradle wrapper and run both Godot headless scripts. Before calling a BLE change qualified, exercise it on two physical Android phones including default MTU fallback and disconnect/restart. Avoid collecting Bluetooth addresses or personal metadata in test logs. Do not commit a binary that does not match the source protocol version.

For iOS changes, run `tests/run_ios_protocol_tests.sh`, rebuild the arm64 static library with `plugin/ios/build.sh`, export the Xcode project and run the physical iOS and mixed-device checks in DEVICE-TEST.md. Do not equate compilation or a simulator run with radio qualification.
