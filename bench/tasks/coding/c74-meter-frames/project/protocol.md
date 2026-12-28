# Meter protocol

Frames over TCP, meter -> server:

    0xAA 0x55 | type (1) | length (2, big-endian) | payload (length bytes) | crc (2, big-endian)

- crc is CRC-16/CCITT-FALSE (poly 0x1021, start 0xFFFF, no reflection, no xor out) over type, length and payload.
- type 1, reading: meter id (4 bytes), time (4 bytes, seconds), value (4 bytes, signed, watt-hours), all big-endian.
- type 2, hello: the meter id (4 bytes).  type 3, ping: no payload.
- A payload is never longer than 512 bytes.
- A frame with a wrong crc or an impossible length is thrown away; the reader then looks for the next 0xAA 0x55, which may start inside the thrown-away bytes.
- A connection that sends no complete frame for 60 seconds is closed.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
