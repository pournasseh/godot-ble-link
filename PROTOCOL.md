# BLE Link Open Mode wire protocol

This document describes Open Mode. The opt-in Secure Mode extension is specified in [SECURE-PROTOCOL.md](SECURE-PROTOCOL.md); the modes are deliberately not interoperable.

All characteristic values are bounded by `min(ATT_MTU - 3, 512)`; at the default MTU of 23 that is 20 bytes. GATT RX uses writes with response, TX uses indications. The CCCD must be enabled for indications before greeting. Both endpoints must use compatible addon builds.

Discovery: the service UUID remains the filter. Scan response manufacturer data contains version 2, a big-endian four-byte election token, and 0–22 bytes of publicly visible info. The experimental manufacturer identifier is 0xFFFF; production compliance is an outstanding item. Foreground iOS cannot supply manufacturer data, so it advertises the same service UUID and a local name of B2 followed by six uppercase base-36 digits encoding a nonzero 31-bit election token. The matching Android discovery code recognizes that complete marker if manufacturer data is absent. iOS discovery info is empty until the ordinary greeting. Missing/truncated local names can prevent automatic role election or Android discovery of an iOS host. Explicit iOS JOIN can use a UUID-only advertisement; the wire greeting is still required.

Frame layout: 1-byte kind + 4-byte big-endian sequence/ID + payload. Each direction has its own sequence starting at zero. The sequence increments for every greeting or data frame, with 32-bit wraparound. ACKs use a separate namespace and do not advance the sequence.

| Kind | Value | Meaning |
|---|---:|---|
| HELLO_MORE | 1 | Nonfinal greeting fragment |
| HELLO_END | 2 | Final greeting fragment |
| DATA_MORE | 3 | Nonfinal message fragment |
| DATA_END | 4 | Final message fragment; sequence is message ID |
| ACK | 5 | Exactly 5 bytes; ID of accepted final data frame |

The client greets first. The host claims a subscribed connection only after the first valid-looking greeting frame, then replies after assembling the full greeting. Each receiver accepts exactly one greeting, then data. Limits: greeting 22 bytes, data 1 MiB, nonfinal fragments must have payload, unknown kinds or sequence gaps fail the session. A final frame may contain zero bytes.

Sender reserves a slot and payload bytes before posting work to the handler. Frames are generated incrementally, using the MTU current when the next frame is prepared. Only one data/hello frame is materialized in the operation queue, plus bounded control ACKs; the message payload remains reserved. The frame is retained until the GATT completion callback succeeds. Immediate API rejection gets at most eight submission attempts; asynchronous failure or 8-second callback timeout ends the session, because delivery is ambiguous. A completed data message remains reserved until matching ACK, with a 20-second ACK deadline after final-frame completion. ACK is generated only after validation and admission to the remote transport event queue. ACKs may bypass queued unsent data but not an in-flight GATT operation or the exact frame awaiting retry. If a rejected frame no longer fits a reduced MTU, the session terminates rather than silently changing the assigned sequence. The receiver reserves terminal event capacity and does not evict admitted messages on queue overflow. ACK does not mean application processing. No blind retransmission of ambiguous frames; no cross-session replay. Assembly has a 15-second inactivity timeout, and handshake has a 12-second deadline. No crypto or authentication.

The codec, assembler, reliable channel, serial frame queue and session state transitions are independently testable. Fake-scheduler tests cover ACK timing and failure paths; Android callback ordering, integration and actual timing still require device qualification. Desktop TCP emulation is a different local protocol and does not simulate BLE framing or ACK behavior.

See [ERROR-CODES.md](ERROR-CODES.md) for the error contract. The Kotlin two-ended harness exercises real ReliableChannel instances through fake transports and schedulers, not Android or radio integration.
