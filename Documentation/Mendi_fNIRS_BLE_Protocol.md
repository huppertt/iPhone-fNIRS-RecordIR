# Mendi fNIRS BLE protocol and decoding

## Scope and evidence

This note describes the Mendi fNIRS interface implemented by this app's
`MendiManager`. UUIDs and commands below are directly represented in the app;
the payload interpretation reflects its current decoder and optical mapping.
Treat this as an implementation reference, not a vendor guarantee: confirm
against the exact headset firmware and capture real BLE traffic before shipping
an independent client.

## BLE session

The client scans while Bluetooth is powered on and selects a peripheral whose
advertised/local name is `Mendi`. It discovers services and characteristics,
then identifies the following characteristics by UUID (the app does not rely
on a service UUID):

| Purpose | UUID | App behavior |
|---|---|---|
| fNIRS data | `FC3EABB1-C6C4-49E6-922A-6E551C455AF5` | Enable notifications for acquisition |
| Acquisition command | `FC3EABB2-C6C4-49E6-922A-6E551C455AF5` | Write command with response |
| Standard Battery Level | `2A19` | Read/subscribe when available; one-byte percentage |
| Vendor battery status | `FC3EABB4-C6C4-49E6-922A-6E551C455AF5` | Read/subscribe when available; protobuf-like status |

Acquisition start order in the app is subscribe to data notifications, then
write `10 1E 1D 00 01 00 00`. Stop disables notifications and writes
`10 1E 1D 00 00 00 00`. Both writes use GATT write-with-response. Check
write/subscription completion and peripheral errors in a production client.

## fNIRS notification payload

Each notification is decoded as a protobuf wire-format message. The app expects
top-level field numbers 1 through 16; the optical data is in fields 8 through
16. The decoder accepts protobuf varints (wire type 0) and fixed 32-bit floats
(wire type 5) for numeric values. Negative varints must be interpreted as
signed two's-complement 64-bit values rather than huge unsigned readings.
Unknown fields should be skipped according to their wire type. The app's
generic decoder is permissive and is not a complete hardened protobuf parser;
validate lengths and malformed/truncated data in a new implementation.

| Field | Meaning used by app |
|---:|---|
| 1–7 | Present in observed frames; currently not used for fNIRS processing |
| 8 | Left optode 805 nm intensity |
| 9 | Left optode 660 nm intensity |
| 10 | Left optode LED-off ambient reference |
| 11 | Right optode 805 nm intensity |
| 12 | Right optode 660 nm intensity |
| 13 | Right optode LED-off ambient reference |
| 14 | Short-separation optode 805 nm intensity |
| 15 | Short-separation optode 660 nm intensity |
| 16 | Short-separation optode LED-off ambient reference |

The three detector triplets are ordered by optode, not by wavelength. The
third value in each triplet is an ambient reference, not a third tissue channel.
The app subtracts the matching ambient value from both wavelength measurements:

```text
corrected = max(raw_intensity - ambient_reference, 1)
```

The floor of 1 count prevents a non-positive value from making a later
logarithm invalid; it does not restore a signal buried by ambient light.
Preserve raw and ambient values if offline recalculation/quality review is
needed. Wavelength-to-channel mapping is:

```text
left:  805=field 8, 660=field 9, ambient=field 10
right: 805=field 11, 660=field 12, ambient=field 13
short: 805=field 14, 660=field 15, ambient=field 16
```

The downstream app represents optical samples in the order
`[Right660, Right805, Left660, Left805, Short660, Short805]`. This is a
processing convention, not the wire order.

## Python example: decode optical fields

This compact example decodes protobuf numeric wire values for fields 8–16.
It intentionally errors on unsupported/truncated values rather than treating
bad bytes as valid measurements. It covers varint and fixed32 values used by
the app; add tests for any additional field encodings found in device captures.

```python
import struct


def read_varint(data: bytes, pos: int) -> tuple[int, int]:
    value = 0
    for shift in range(0, 70, 7):
        if pos >= len(data):
            raise ValueError("truncated protobuf varint")
        byte = data[pos]
        pos += 1
        value |= (byte & 0x7F) << shift
        if byte < 0x80:
            return value, pos
    raise ValueError("protobuf varint exceeds 10 bytes")


def decode_numeric_fields(data: bytes) -> dict[int, int | float]:
    fields: dict[int, int | float] = {}
    pos = 0
    while pos < len(data):
        tag, pos = read_varint(data, pos)
        number, wire = tag >> 3, tag & 7
        if number == 0:
            raise ValueError("invalid protobuf field number")
        if wire == 0:
            value, pos = read_varint(data, pos)
            if number in range(8, 17):
                # The device's signed integer readings use int64/two's-complement
                # semantics in observed packets.
                if value >= 1 << 63:
                    value -= 1 << 64
                fields[number] = value
        elif wire == 1:
            if pos + 8 > len(data):
                raise ValueError("truncated fixed64")
            pos += 8  # Not used by the current optical mapping.
        elif wire == 2:
            length, pos = read_varint(data, pos)
            if pos + length > len(data):
                raise ValueError("truncated length-delimited field")
            pos += length  # Skip unrelated fields.
        elif wire == 5:
            if pos + 4 > len(data):
                raise ValueError("truncated fixed32")
            if number in range(8, 17):
                fields[number] = struct.unpack_from("<f", data, pos)[0]
            pos += 4
        else:
            raise ValueError(f"unsupported protobuf wire type {wire}")
    return fields


def decode_mendi_fnirs(notification: bytes) -> dict[str, float]:
    f = decode_numeric_fields(notification)
    if not all(n in f for n in range(8, 17)):
        raise ValueError("missing one or more Mendi optical fields 8–16")

    def corrected(raw_field: int, ambient_field: int) -> float:
        return max(float(f[raw_field]) - float(f[ambient_field]), 1.0)

    return {
        "left_805": corrected(8, 10),
        "left_660": corrected(9, 10),
        "right_805": corrected(11, 13),
        "right_660": corrected(12, 13),
        "short_805": corrected(14, 16),
        "short_660": corrected(15, 16),
        "ambient_left": float(f[10]),
        "ambient_right": float(f[13]),
        "ambient_short": float(f[16]),
    }
```

For acquisition, use a BLE library's notification callback on the data
characteristic and transmit the documented command byte strings to the command
characteristic. The example above is the notification decoder; it is not a
drop-in BLE connection manager.

## Battery notes

When the standard Battery Level characteristic is available, the app treats
its single byte (0–100) as authoritative. Otherwise the vendor characteristic
is parsed as protobuf varints: field 1 is millivolts, field 2 charging state,
field 3 USB-connected state. The app's estimated percent maps 3,600–4,100 mV
linearly to 0–100 and clamps to that range. Battery handling is independent of
fNIRS acquisition.

## Implementation checklist

- Discover by characteristic UUID; do not assume a particular service UUID.
- Subscribe before issuing start; use write-with-response as observed.
- Parse each notification as its own message, but test captured data for
  fragmentation/aggregation behavior on the target firmware.
- Preserve signedness, ambient references, timestamping, and sample order.
- Record packet lengths, decode failures, notification loss, and reconnects.
- Validate the field map experimentally with each optode covered in turn.
