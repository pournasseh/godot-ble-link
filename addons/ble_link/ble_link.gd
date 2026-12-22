class_name BleLink
extends Node
## Links two phones over Bluetooth Low Energy: no pairing, Wi-Fi, internet or server.
##
## Add one BleLink to the scene, call [method prepare] once (it asks for the Bluetooth
## permission and to switch Bluetooth on), then [method start]. In [constant Mode.AUTO]
## both players press the same button and devices link based on signal strength; one side
## becomes the host. Messages are framed and acknowledged by the remote transport; failures end the session.
## [br][br]
## Works on Android (Gradle build) and foreground iOS (Open Mode). On desktop, an emulation links two
## running instances on the same computer over loopback TCP, for development.

## Result of [method prepare]: ready, unsupported, permission_needed, permission_denied,
## bluetooth_off or location_off (Android 11 and older only).
signal status_changed(status: String)
## The link moved to another [enum State].
signal state_changed(state: State)
## A device running the same service is nearby. Repeats about once a second while seen.
signal peer_found(peer_id: String, info: PackedByteArray, rssi: int)
## The link is ready for [method send]. [param peer_info] is the other side's start info.
signal connected(is_host: bool, peer_info: PackedByteArray)
## The other side left, walked out of range or switched Bluetooth off.
signal disconnected(reason: String)
## One whole message from the other side.
signal message_received(data: PackedByteArray)
## Searching or connecting failed; [param reason] is a short code for logs.
signal failed(reason: String)

enum Mode {
	AUTO, ## Search and be found at once; chooses a recently seen strong signal.
	HOST, ## Only be found; the first device that joins is linked.
	JOIN, ## Only search; report [signal peer_found] and wait for [method connect_to].
}

enum State { IDLE, SEARCHING, CONNECTING, CONNECTED }

## Bytes of start info each side can show the other before and after linking.
const MAX_INFO := 22
## Largest single message.
const MAX_MESSAGE := 1 << 20
## Secure Mode requires a high-entropy 32-byte pre-shared key.
const SECURE_KEY_SIZE := 32

## The Android plugin's engine singleton. It must not be "BleLink": engine singletons
## are GDScript globals and would hide this class.
const ANDROID_SINGLETON := "BleLinkAndroid"
const IOS_BACKEND := "BleLinkIOS"
const IOS_EXTENSION := "res://addons/ble_link/bin/ble_link_ios.gdextension"
const _Loopback := preload("res://addons/ble_link/ble_link_loopback.gd")
const _STATES := {"idle": State.IDLE, "searching": State.SEARCHING, "connecting": State.CONNECTING, "connected": State.CONNECTED}

## Identifies your game: devices only find others with the same UUID. Use your own.
@export var service_uuid := "5106015c-e0e5-4a44-9cef-1eb67e904b9e"
## On desktop, link two instances of the project running on this computer.
@export var desktop_emulation := true

var state := State.IDLE
var is_host := false
## The other side's start info, once connected.
var peer_info := PackedByteArray()

static var _android_owner: WeakRef
static var _ios_owner: WeakRef
static var _ios_load_attempted := false
var _backend: Object
var _epoch := 0
var _polling := false
var _peer_owner: WeakRef
const MAX_EVENTS_PER_POLL := 32


## True when this device can link: Android with the plugin, or desktop emulation.
func is_supported() -> bool:
	return _get_backend() != null


## ready, unsupported, busy, permission_needed, bluetooth_off or location_off.
func get_status() -> String:
	var backend := _get_backend()
	if backend == null:
		return "busy" if Engine.has_singleton(ANDROID_SINGLETON) or (OS.has_feature("ios") and ClassDB.class_exists(IOS_BACKEND)) else "unsupported"
	return String(backend.getStatus())


## Asks for anything missing, then emits [signal status_changed].
func prepare() -> void:
	var backend := _get_backend()
	if backend == null:
		status_changed.emit.call_deferred(get_status())
	else:
		backend.prepare()


## Opens system settings: "app" (to allow a refused permission), "location" or "bluetooth".
func open_settings(page := "app") -> void:
	var backend := _get_backend()
	if backend != null:
		backend.openSettings(page)


## Starts searching; [param info] (up to [constant MAX_INFO] bytes) is shown to the other side.
func start(mode := Mode.AUTO, info := PackedByteArray()) -> bool:
	var backend := _get_backend()
	if backend == null or state != State.IDLE or info.size() > MAX_INFO:
		return false
	if not backend.start(service_uuid, mode, info):
		return false
	_epoch += 1
	is_host = false
	peer_info = PackedByteArray()
	_set_state(State.SEARCHING)
	return true


## Starts Android-only authenticated encryption. Never falls back to Open Mode.
## key must contain 32 random bytes shared privately with the intended peer.
func start_secure(key: PackedByteArray, mode := Mode.AUTO, info := PackedByteArray()) -> bool:
	if key.size() != SECURE_KEY_SIZE or state != State.IDLE or info.size() > MAX_INFO:
		return false
	var backend := _get_backend()
	# Android plugin methods dispatch dynamically; Object.has_method() does not list them.
	if backend == null or not Engine.has_singleton(ANDROID_SINGLETON):
		return false
	if not backend.startSecure(service_uuid, mode, info, key):
		return false
	_epoch += 1
	is_host = false
	peer_info = PackedByteArray()
	_set_state(State.SEARCHING)
	return true


## In [constant Mode.JOIN], links to a device from [signal peer_found].
func connect_to(peer_id: String) -> void:
	var backend := _get_backend()
	if backend != null:
		backend.connectTo(peer_id)


## Leaves the link or stops searching; the other side receives [signal disconnected].
func stop() -> void:
	_stop_with_reason("local_stop")


func _stop_with_reason(reason: String) -> void:
	var backend := _get_backend()
	if backend == null or state == State.IDLE:
		return
	var was_linked := is_linked()
	_epoch += 1
	var epoch := _epoch
	backend.stop()
	_set_state(State.IDLE)
	if was_linked and epoch == _epoch:
		disconnected.emit(reason)


## Queues one message for the other side. False if disconnected, oversized or backpressured.
## True means accepted locally, not yet delivered to the remote game.
func send(data: PackedByteArray) -> bool:
	if state != State.CONNECTED or data.size() > MAX_MESSAGE:
		return false
	var backend := _get_backend()
	return backend != null and backend.send(data)


func is_linked() -> bool:
	return state == State.CONNECTED


## Delivers waiting events. Called every frame; call it yourself if processing is off.
func poll() -> void:
	var backend := _get_backend()
	if backend == null or _polling:
		return
	_polling = true
	var epoch := _epoch
	for i in MAX_EVENTS_PER_POLL:
		var event: Dictionary = backend.poll()
		if event.is_empty() or epoch != _epoch:
			break
		_handle(event)
		if epoch != _epoch:
			break
	_polling = false


func _process(_delta: float) -> void:
	poll()


func _exit_tree() -> void:
	stop()
	if _android_owner != null and _android_owner.get_ref() == self:
		_android_owner = null
	if _ios_owner != null and _ios_owner.get_ref() == self:
		_ios_owner = null
	_backend = null


func _get_backend() -> Object:
	if _backend == null:
		if Engine.has_singleton(ANDROID_SINGLETON):
			if _android_owner != null and _android_owner.get_ref() != null and _android_owner.get_ref() != self:
				return null
			_android_owner = weakref(self)
			_backend = Engine.get_singleton(ANDROID_SINGLETON)
		elif OS.has_feature("ios"):
			if not ClassDB.class_exists(IOS_BACKEND) and not _ios_load_attempted:
				_ios_load_attempted = true
				if FileAccess.file_exists(IOS_EXTENSION):
					GDExtensionManager.load_extension(IOS_EXTENSION)
			if not ClassDB.class_exists(IOS_BACKEND):
				return null
			if _ios_owner != null and _ios_owner.get_ref() != null and _ios_owner.get_ref() != self:
				return null
			_ios_owner = weakref(self)
			_backend = ClassDB.instantiate(IOS_BACKEND)
		elif desktop_emulation and OS.has_feature("pc"):
			_backend = _Loopback.new()
	return _backend


func _handle(event: Dictionary) -> void:
	match String(event.get("type", "")):
		"status":
			status_changed.emit(String(event.status))
		"state":
			# A search stopped here is already idle; late events from it are dropped.
			if state != State.IDLE:
				var next: State = _STATES.get(String(event.state), State.IDLE)
				# Connection is established by the connected event, not a state hint.
				if next != State.CONNECTED:
					_set_state(next)
		"peer":
			if state == State.SEARCHING:
				peer_found.emit(String(event.id), PackedByteArray(event.info), int(event.rssi))
		"connected":
			if state == State.SEARCHING or state == State.CONNECTING:
				var epoch := _epoch
				is_host = bool(event.is_host)
				peer_info = PackedByteArray(event.info)
				_set_state(State.CONNECTED)
				if epoch == _epoch and is_linked():
					connected.emit(is_host, peer_info)
		"disconnected":
			if state == State.CONNECTED:
				var epoch := _epoch
				_set_state(State.IDLE)
				if epoch == _epoch:
					disconnected.emit(String(event.reason))
		"message":
			if state == State.CONNECTED:
				message_received.emit(PackedByteArray(event.data))
		"error":
			if state != State.IDLE:
				failed.emit(String(event.message))


func _set_state(next: State) -> void:
	if next == state:
		return
	state = next
	state_changed.emit(next)
