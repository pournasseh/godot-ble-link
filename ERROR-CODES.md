# Error handling contract

`BleLink.send()` returns `true` only when a message is accepted by the local queue. A `false` return means not connected, oversized, or backpressured; inspect link state and payload size before retrying. `BleMultiplayerPeer` maps backpressure to `ERR_BUSY`. Do not blindly retry game actions after a disconnect: application delivery may be ambiguous even if transport ACK was received. No cross-session replay or automatic reattachment is implemented.

`failed(reason)` reports failures before connection, and `disconnected(reason)` reports a connected session ending. A connect attempt may emit a failure before resuming search. Existing string codes remain valid. New codes are listed below; GATT error families retain their decimal status suffix for diagnostics. Consumers should tolerate unknown reasons and avoid matching human-readable log messages.

| Code / family | Meaning and policy |
|---|---|
| `local_stop`, `peer_left`, `session_changed` | Local stop, remote disconnect, or stale multiplayer session. Explicit restart is available. |
| `bluetooth_off`, `permission_revoked`, `bluetooth_state_error` | Platform became unavailable; stop, clean up, prepare again when ready. |
| `unsupported`, `advertise_unsupported`, `scan_unavailable`, `service_missing` | Capability or service unavailable. |
| `scan_failed[_N]`, `advertise_failed[_N]`, `server_failed[_N]`, `discovery_failed`, `notification_setup_failed`, `subscribe_failed[_N]`, `connect_failed[_N]` | BLE setup or connection failure; existing bounded connection-attempt policy applies before connection. `_N` is the platform status. |
| `connect_timeout`, `handshake_timeout` | Connection or greeting did not complete on time. |
| `send_rejected` | Eight definite submission rejections exhausted; end session. |
| `send_failed_N`, `send_timeout` | Asynchronous send failure or absent completion; no blind retransmission. |
| `ack_timeout`, `bad_ack`, `unexpected_ack` | Missing or invalid application-level transport ACK; end session. |
| `protocol_error`, `unexpected_hello`, `unexpected_data`, `assembly_timeout` | Invalid ordering, framing or incomplete payload; end session. |
| `subscription_disabled`, `write_response_failed`, `descriptor_response_failed` | Active GATT subscription/write response failed; end session. |
| `transport_unavailable`, `mtu_changed_during_retry`, `send_state_error` | Active transport missing, rejected frame no longer fits current MTU, or invalid send state; fail closed. |
| `event_queue_full`, `ack_queue_full`, `callback_queue_full`, `packet_queue_full` | Inbound admission or callback/packet budget exhausted. Terminate with an explicit reason; do not acknowledge a rejected transport message. Already accepted transport events are retained until polled, unless the caller explicitly stops/restarts. The higher-level multiplayer adapter may discard unconsumed packets on disconnect. |
| `read_failed`, `write_failed`, `receive_queue_full`, `send_queue_full`, `invalid_frame_size`, `bad_handshake`, `service_mismatch`, `unexpected_beacon` | Desktop TCP emulation failures; emulator is not a BLE wire simulator. |

`settings_unavailable` can be emitted by native permission/settings preparation. Preparation also emits status values rather than a connection failure; see README.

The ACK confirms admission to the remote transport queue only, never RPC execution, game-state persistence or end-to-end exactly-once delivery. Event queue capacity reserves two slots for the terminal reason and idle state. The ordinary capacity is 254 of 256 entries; total byte limit remains 2 MiB. Explicit stop/restart deliberately discards old events and pending transmissions.

## Secure Mode reasons

| Code | Meaning |
|---|---|
| `security_auth_failed` | Invalid proof, incompatible mode, wrong key or invalid handshake; terminate without downgrade. |
| `security_invalid_message` | Invalid counter, ciphertext, tag or length; terminate without delivery or ACK. |
| `security_bad_ack` | Incorrect ACK authentication tag; terminate without releasing the reservation. Wrong length or unknown ID may instead report `bad_ack` or `unexpected_ack`. |
| `security_crypto_error` | Local cryptographic operation failed; terminate. |
| `security_protocol_error`, `security_sequence_exhausted` | Invalid secure state or exhausted sequence space; terminate and explicitly establish a fresh session. |

Mixed-mode connections may also end with `protocol_error`, `unexpected_hello`, or a normal connection/handshake timeout. No automatic fallback is performed. `start_secure()` returns false for an invalid key length or unsupported backend.

On iOS, `app_backgrounded` ends a foreground-only session; permission refusal reports `permission_denied`. CoreBluetooth setup/write failures use the corresponding generic string code if no Android-style numeric status exists.
