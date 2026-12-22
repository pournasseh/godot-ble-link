extends Control
## BLE Link demo: link two phones, measure round trips and throughput, then switch to
## Godot RPCs. Run two instances on a desktop to try it without phones.

const PING := 1
const PONG := 2
const BULK := 3
const BULK_ACK := 4
const SWITCH := 5
const BULK_SIZE := 200 * 1024

var link := BleLink.new()
var taps := 0

var _status: Label
var _log: RichTextLabel
var _peers: VBoxContainer
var _search_row: HBoxContainer
var _linked_row: GridContainer
var _tap_button: Button
var _raw_buttons: Array[Button] = []
var _bulk_started := 0
var _secure_toggle: CheckButton
var _key_input: LineEdit
var _preparing := false
var _start_generation := 0
var _secure_session := false


func _ready() -> void:
	add_child(link)
	link.status_changed.connect(_on_status)
	link.state_changed.connect(_on_state)
	link.peer_found.connect(_on_peer)
	link.connected.connect(_on_connected)
	link.disconnected.connect(func(reason: String) -> void: _say("Disconnected: %s" % reason))
	link.failed.connect(func(reason: String) -> void: _say("Failed: %s" % reason))
	link.message_received.connect(_on_message)
	multiplayer.peer_connected.connect(func(id: int) -> void: _say("RPC peer %d connected" % id))
	_build()
	_on_state(link.state)
	_say("Bluetooth: %s" % link.get_status())


func _build() -> void:
	var margin := MarginContainer.new()
	margin.set_anchors_preset(Control.PRESET_FULL_RECT)
	for side in ["left", "right", "top", "bottom"]:
		margin.add_theme_constant_override("margin_" + side, 32)
	add_child(margin)
	var column := VBoxContainer.new()
	column.add_theme_constant_override("separation", 20)
	margin.add_child(column)

	var title := Label.new()
	title.text = "BLE Link demo"
	title.add_theme_font_size_override("font_size", 44)
	column.add_child(title)
	_status = Label.new()
	_status.add_theme_font_size_override("font_size", 30)
	column.add_child(_status)

	_secure_toggle = CheckButton.new()
	_secure_toggle.text = "Secure Mode (Android)"
	_secure_toggle.disabled = not OS.has_feature("android")
	column.add_child(_secure_toggle)
	_key_input = LineEdit.new()
	_key_input.placeholder_text = "Shared key: 64 hexadecimal characters"
	_key_input.secret = true
	_key_input.max_length = 64
	_key_input.visible = false
	column.add_child(_key_input)
	_secure_toggle.toggled.connect(func(enabled: bool) -> void: _key_input.visible = enabled)

	_search_row = HBoxContainer.new()
	_search_row.add_theme_constant_override("separation", 12)
	column.add_child(_search_row)
	_search_row.add_child(_button("Find a friend", _begin.bind(BleLink.Mode.AUTO)))
	_search_row.add_child(_button("Host", _begin.bind(BleLink.Mode.HOST)))
	_search_row.add_child(_button("Join", _begin.bind(BleLink.Mode.JOIN)))
	_peers = VBoxContainer.new()
	column.add_child(_peers)

	_linked_row = GridContainer.new()
	_linked_row.columns = 2
	_linked_row.add_theme_constant_override("h_separation", 12)
	_linked_row.add_theme_constant_override("v_separation", 12)
	column.add_child(_linked_row)
	for raw in [_button("Ping", _ping), _button("Send 200 KB", _bulk), _button("Use RPC", _use_rpc)]:
		_raw_buttons.append(raw)
		_linked_row.add_child(raw)
	_tap_button = _button("Tap (RPC): 0", func() -> void: tapped.rpc())
	_tap_button.disabled = true
	_linked_row.add_child(_tap_button)

	column.add_child(_button("Stop", _stop))
	_log = RichTextLabel.new()
	_log.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_log.scroll_following = true
	_log.add_theme_font_size_override("normal_font_size", 24)
	column.add_child(_log)


func _button(text: String, action: Callable) -> Button:
	var button := Button.new()
	button.text = text
	button.custom_minimum_size = Vector2(0, 96)
	button.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	button.add_theme_font_size_override("font_size", 28)
	button.pressed.connect(action)
	return button


## Makes sure Bluetooth is usable, then starts searching in the chosen mode.
func _begin(mode: BleLink.Mode) -> void:
	if _preparing or link.state != BleLink.State.IDLE:
		return
	var secure := _secure_toggle.button_pressed
	var key := PackedByteArray()
	if secure:
		var encoded := _key_input.text.strip_edges()
		if not _is_key_hex(encoded):
			_say("Secure Mode needs a 64-character hexadecimal key.")
			return
		key = encoded.hex_decode()
		if key.size() != BleLink.SECURE_KEY_SIZE:
			_say("Invalid shared key.")
			return
	_preparing = true
	_start_generation += 1
	var generation := _start_generation
	var status := link.get_status()
	if status != "ready":
		_say("Asking for Bluetooth (%s)..." % status)
		link.prepare()
		var answer: String = await link.status_changed
		if generation != _start_generation:
			key.fill(0)
			return
		if answer != "ready":
			_preparing = false
			key.fill(0)
			_say("Bluetooth not ready: %s" % answer)
			if answer == "permission_denied":
				link.open_settings("app")
			return
	_preparing = false
	var name := OS.get_model_name().left(BleLink.MAX_INFO).to_utf8_buffer().slice(0, BleLink.MAX_INFO)
	_secure_session = secure
	var started := link.start_secure(key, mode, name) if secure else link.start(mode, name)
	key.fill(0)
	if not started:
		_secure_session = false
		_say("Could not start %s Mode" % ("Secure" if secure else "Open"))


func _is_key_hex(value: String) -> bool:
	if value.length() != 64:
		return false
	for i in value.length():
		if not "0123456789abcdefABCDEF".contains(value[i]):
			return false
	return true


func _stop() -> void:
	_start_generation += 1
	_preparing = false
	_set_rpc(false)
	link.stop()


func _on_status(status: String) -> void:
	_say("Bluetooth: %s" % status)


func _on_state(state: BleLink.State) -> void:
	_status.text = ["Idle", "Searching nearby...", "Connecting...", "Connected"][state]
	_search_row.visible = state == BleLink.State.IDLE
	_linked_row.visible = state == BleLink.State.CONNECTED
	_secure_toggle.disabled = state != BleLink.State.IDLE or not OS.has_feature("android")
	_key_input.editable = state == BleLink.State.IDLE
	if state != BleLink.State.SEARCHING:
		for child in _peers.get_children():
			child.queue_free()
	if state == BleLink.State.IDLE:
		_bulk_started = 0
		_set_rpc(false)


func _on_peer(peer_id: String, info: PackedByteArray, rssi: int) -> void:
	var name := info.get_string_from_utf8()
	var label := "%s  (%d dBm)" % [name if not name.is_empty() else "Nearby player", rssi]
	for child: Button in _peers.get_children():
		if child.get_meta("peer") == peer_id:
			child.text = label
			return
	var button := _button(label, link.connect_to.bind(peer_id))
	button.set_meta("peer", peer_id)
	_peers.add_child(button)


func _on_connected(is_host: bool, info: PackedByteArray) -> void:
	_say("Linked (%s Mode) with %s as %s" % ["Secure" if _secure_session else "Open", info.get_string_from_utf8(), "host" if is_host else "client"])


func _ping() -> void:
	if not link.send(_packet(PING, Time.get_ticks_usec())):
		_say("Ping refused: disconnected or queue full")


func _bulk() -> void:
	if _bulk_started != 0:
		_say("Bulk transfer already pending; stop/restart if it times out.")
		return
	var data := PackedByteArray()
	data.resize(BULK_SIZE)
	for i in data.size():
		data[i] = i % 251
	_bulk_started = Time.get_ticks_msec()
	if not link.send(PackedByteArray([BULK]) + data):
		_bulk_started = 0
		_say("Bulk send refused")
		return
	_say("Sending %d KB..." % (BULK_SIZE / 1024))


## Tells the other side first: messages arrive in order, so no RPC can overtake it.
func _use_rpc() -> void:
	if link.send(PackedByteArray([SWITCH])):
		_set_rpc(true)


func _set_rpc(enabled: bool) -> void:
	multiplayer.multiplayer_peer = BleMultiplayerPeer.new(link) if enabled else null
	_tap_button.disabled = not enabled
	for raw in _raw_buttons:
		raw.disabled = enabled
	if enabled:
		_say("Both sides now talk through Godot RPCs")


@rpc("any_peer", "call_local", "reliable")
func tapped() -> void:
	taps += 1
	_tap_button.text = "Tap (RPC): %d" % taps


func _on_message(data: PackedByteArray) -> void:
	if multiplayer.multiplayer_peer is BleMultiplayerPeer or data.is_empty():
		return
	if data[0] in [PING, PONG] and data.size() != 9:
		return
	if data[0] in [SWITCH, BULK_ACK] and data.size() != 1:
		return
	if data[0] == BULK and data.size() != BULK_SIZE + 1:
		return
	match data[0]:
		PING:
			if not link.send(_packet(PONG, data.decode_s64(1))):
				_say("Pong refused")
		PONG:
			_say("Round trip: %.1f ms" % ((Time.get_ticks_usec() - data.decode_s64(1)) / 1000.0))
		BULK:
			var intact := data.size() == BULK_SIZE + 1
			for i in range(1, data.size()):
				intact = intact and data[i] == (i - 1) % 251
			_say("Received %d KB, %s" % [(data.size() - 1) / 1024, "intact" if intact else "CORRUPT"])
			if intact and not link.send(PackedByteArray([BULK_ACK])):
				_say("Bulk ACK refused")
		SWITCH:
			_set_rpc(true)
		BULK_ACK:
			if _bulk_started == 0:
				return
			var seconds := maxf(0.001, (Time.get_ticks_msec() - _bulk_started) / 1000.0)
			_bulk_started = 0
			_say("200 KB delivered in %.1f s (%.1f KB/s)" % [seconds, BULK_SIZE / 1024.0 / seconds])


func _packet(kind: int, value: int) -> PackedByteArray:
	var data := PackedByteArray([kind])
	data.resize(9)
	data.encode_s64(1, value)
	return data


func _say(text: String) -> void:
	if _log.get_paragraph_count() > 200:
		_log.clear()
	_log.add_text("%s\n" % text)
