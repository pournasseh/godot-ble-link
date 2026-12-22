@tool
extends EditorPlugin
## Adds native libraries and platform configuration to exports. Requires Project > Export > Android >
## Gradle Build > Use Gradle Build, with the Android build template installed.

var _export: AndroidExport
var _ios_export: IOSExport


func _enter_tree() -> void:
	_export = AndroidExport.new()
	add_export_plugin(_export)
	_ios_export = IOSExport.new()
	add_export_plugin(_ios_export)


func _exit_tree() -> void:
	remove_export_plugin(_ios_export)
	_ios_export = null
	remove_export_plugin(_export)
	_export = null


class AndroidExport extends EditorExportPlugin:
	func _get_name() -> String:
		return "BleLink"

	func _supports_platform(platform: EditorExportPlatform) -> bool:
		return platform is EditorExportPlatformAndroid

	func _get_android_libraries(_platform: EditorExportPlatform, _debug: bool) -> PackedStringArray:
		if not FileAccess.file_exists("res://addons/ble_link/bin/ble_link.aar"):
			push_error("BLE Link: Android AAR missing. Run plugin/gradlew :ble_link:copyToAddon before exporting.")
		return PackedStringArray(["ble_link/bin/ble_link.aar"])


class IOSExport extends EditorExportPlugin:
	func _get_name() -> String:
		return "BleLinkIOS"

	func _supports_platform(platform: EditorExportPlatform) -> bool:
		return platform is EditorExportPlatformIOS

	# Do not install an iOS-only .gdextension in the editor: Godot 4.6/4.7
	# otherwise reports an error on every Android/desktop startup.
	func _export_begin(_features: PackedStringArray, _is_debug: bool, _path: String, _flags: int) -> void:
		const descriptor := "res://addons/ble_link/bin/ble_link_ios.gdextension"
		const archive := "res://addons/ble_link/bin/BleLinkIOS.xcframework"
		if not FileAccess.file_exists(descriptor + ".in") or not FileAccess.file_exists(archive + "/Info.plist"):
			push_error("BLE Link: iOS library missing. Run plugin/ios/build.sh before exporting.")
			return
		add_file(descriptor, FileAccess.get_file_as_bytes(descriptor + ".in"), false)
		const license := "res://addons/ble_link/bin/GODOT-CPP-LICENSE.md"
		add_file(license, FileAccess.get_file_as_bytes(license), false)
		add_ios_framework(archive)
		add_ios_framework("CoreBluetooth.framework")
		add_ios_plist_content("<key>NSBluetoothAlwaysUsageDescription</key><string>Connect to a nearby player over Bluetooth.</string>")
		# The Godot Apple export template supplies these registration hooks for
		# statically linked GDExtensions; register before the engine initializes.
		add_ios_cpp_code("""
extern "C" unsigned char ble_link_ios_init(void *, void *, void *);
extern void register_dynamic_symbol(char *, void *);
extern void add_apple_embedded_platform_init_callback(void (*)());
static void ble_link_ios_register_symbol() {
	static char name[] = "ble_link_ios_init";
	register_dynamic_symbol(name, reinterpret_cast<void *>(&ble_link_ios_init));
}
struct BleLinkIOSStaticRegistration {
	BleLinkIOSStaticRegistration() {
		add_apple_embedded_platform_init_callback(ble_link_ios_register_symbol);
	}
};
static BleLinkIOSStaticRegistration ble_link_ios_static_registration;
""")
