# MUSE fNIRS BLE protocol and decoding

## Scope and evidence

This note describes the MUSE S (Athena) fNIRS BLE path implemented by MuseKit.
The package is a local Swift package at [`MuseKit`](../MuseKit/), referenced by
the app project within this repository. The package mirrors the
OpenMuse Python implementation. Its protocol implementation is in
`Sources/MuseKit/MuseBLEProtocol.swift`, `MuseCentralManager.swift`,
`MusePacketParser.swift`, `MuseSensorConfig.swift`, and `MuseSampleDecoder.swift`.
These details are implementation evidence; validate against the exact headset
model and firmware before building a compatible independent client.

## Data path exposed by this app

The app imports `MuseKit`, obtains its shared `MuseManager`, starts a recording
to a directory, and reads the resulting `optics.csv`. The integration also
supports a MUSE EEG stream in separate CSV output, but this document focuses on
fNIRS. A compatible acquisition implementation must reproduce the SDK's
transport lifecycle before it can produce equivalent data.

| Stage | Verified app behavior |
|---|---|
| Connect and stream | MuseKit uses CoreBluetooth and its `MuseManager` |
| fNIRS recording | Written by the SDK as `optics.csv` in the recording directory |
| Optical wavelengths | MuseKit's Optics16 `p1041` preset maps 660, ambient, 850, and 730 nm blocks |
| Short channels | Short-left and short-right slots in each wavelength block |
| Long channels | Long-left and long-right slots in each wavelength block |
| Ambient correction | The device's analog front end is understood to subtract ambient; block 1 is an ambient/dark reference |

MuseKit writes physically mapped Optics16 CSV columns such as:

```text
OPTICS_SHORT_LEFT_660  OPTICS_SHORT_RIGHT_660  OPTICS_LONG_LEFT_660  OPTICS_LONG_RIGHT_660
OPTICS_SHORT_LEFT_AMB  OPTICS_SHORT_RIGHT_AMB  OPTICS_LONG_LEFT_AMB  OPTICS_LONG_RIGHT_AMB
OPTICS_SHORT_LEFT_850  OPTICS_SHORT_RIGHT_850  OPTICS_LONG_LEFT_850  OPTICS_LONG_RIGHT_850
OPTICS_SHORT_LEFT_730  OPTICS_SHORT_RIGHT_730  OPTICS_LONG_LEFT_730  OPTICS_LONG_RIGHT_730
```

The block-to-wavelength mapping used by MuseKit is block0=660 nm (confirmed),
block1=ambient (confirmed), block2=850 nm and block3=730 nm (currently
assumed; the source notes that physiological evidence is inconclusive).
Within each block, slots are ordered `[SHORT_LEFT, SHORT_RIGHT, LONG_LEFT,
LONG_RIGHT]`. A packet carries one 16-channel Optics16 sample at a nominal
64 Hz. The app's current analysis uses the long-separation 730/850 nm channels
and ignores long-separation 660 nm. Keep the distinction between device stream
rate (64 Hz) and any later filtered/downsampled application output.

## BLE GATT and commands

MuseKit scans with no service filter and recognizes its supported device by the
manager's device-selection logic. It discovers characteristics and uses:

| Purpose | UUID |
|---|---|
| Battery service | `180F` |
| Standard battery level | `2A19` |
| Control | `273E0001-4C4D-454D-96BE-F03BAC821358` |
| EEG data characteristic | `273E0013-4C4D-454D-96BE-F03BAC821358` |
| Other sensor data characteristic | `273E0014-4C4D-454D-96BE-F03BAC821358` |

Both data characteristics can carry multiplexed sensor packet types. MuseKit
enables notifications on the control and data characteristics. Control commands
are ASCII tokens encoded as one length byte followed by the token plus newline,
written without response. The initialization sequence is `v6`, `s`, `h`,
`p1041`, `s`, `dc001`, `dc001`, `L1`, `s`, with short delays between writes.
Halt is command `h`. Treat this sequence as headset/firmware dependent and use
the exact MuseKit implementation as reference.

## Notification packet framing

One BLE notification may contain one or more concatenated packets. Each packet
starts with a 14-byte header:

| Byte offsets | Meaning in MuseKit |
|---|---|
| 0 | Packet length in bytes, including this header |
| 1 | Packet index |
| 2–5 | Little-endian 32-bit device-clock ticks; clock frequency is 256,000 Hz |
| 9 | Packet ID / first sensor TAG |
| 14 onward | Packet data and optional tagged subpackets |

Other header bytes are currently not used by the parser. The first subpacket
contains the packet-ID sensor data directly, with no tag/header. Following
subpackets are `[TAG, subpacket index, 3 other header bytes, data...]`.
Their data length and sensor type are determined by TAG. Packet IDs / TAG
values used by MuseKit include:

| TAG | Type | Channels | Samples | Nominal rate | Data bytes |
|---:|---|---:|---:|---:|---:|
| `0x34` | Optics4 | 4 | 3 | 64 Hz | 30 |
| `0x35` | Optics8 | 8 | 2 | 64 Hz | 40 |
| `0x36` | Optics16 | 16 | 1 | 64 Hz | 40 |
| `0x11` | EEG4 | 4 | 4 | 256 Hz | 28 |
| `0x12` | EEG8 | 8 | 2 | 256 Hz | 28 |
| `0x47` | Accelerometer/gyroscope | 6 | 3 | 52 Hz | 36 |
| `0x88`, `0x98` | Battery/status | 1 | 1 | 0.2/1 Hz | variable |

The parser uses byte 0 as the packet length and the TAG table to select payload
length/configuration. Reject truncated headers and payloads; do not assume one
notification equals one packet or one sample.

## Optics16 numeric decoding

Optics16 sensor payload is 40 bytes containing sixteen unsigned 20-bit values
packed consecutively in LSB-first bit order. Decode value `i` from bit offset
`20*i`, then scale the integer by `1/32768`. The ordering is four blocks of
four spatial positions: `[short-left, short-right, long-left, long-right]`.
The block wavelength assignments are above. Ambient is a separate block
whose light has already been subtracted in the analog front end; preserve it
for diagnostics but do not subtract it again as if it were the Mendi ambient
triplet.

## Python example: decode one Optics16 payload

This decodes the numeric payload after packet/subpacket framing has isolated
the 40-byte TAG `0x36` data section. It does not implement BLE discovery,
control, or packet framing.

```python
def unpack_lsb_bits(data: bytes, start: int, width: int) -> int:
    value = 0
    for bit in range(width):
        byte_index, bit_in_byte = divmod(start + bit, 8)
        if data[byte_index] & (1 << bit_in_byte):
            value |= 1 << bit
    return value


def decode_optics16(payload: bytes) -> dict[str, float]:
    if len(payload) < 40:
        raise ValueError("Optics16 payload must contain at least 40 bytes")
    raw = [unpack_lsb_bits(payload, index * 20, 20) for index in range(16)]
    positions = ("SHORT_LEFT", "SHORT_RIGHT", "LONG_LEFT", "LONG_RIGHT")
    wavelengths = (660, "AMB", 850, 730)
    return {
        f"OPTICS_{position}_{wavelength}": raw[block * 4 + slot] / 32768.0
        for block, wavelength in enumerate(wavelengths)
        for slot, position in enumerate(positions)
    }


# `optics_payload` is the isolated 40-byte subpacket for TAG 0x36.
sample = decode_optics16(optics_payload)
print(sample["OPTICS_LONG_LEFT_850"], sample["OPTICS_LONG_LEFT_730"])
```

## Decoding and downstream expectations

For fNIRS, preserve synchronized timestamp/value rows for left-long,
right-long, left-short, and right-short channels and each supported wavelength.
Do not treat the SDK-produced intensity values as Mendi-style raw-plus-ambient
triplets; the app's MUSE path assumes ambient correction has already happened.
Downstream analysis derives optical calibration and HbO₂/HbR estimates from
the long-channel 730/850 nm signals. Short channels are retained as a distinct
short-separation measure.

The app's analysis expects the SDK's optical samples as floating-point values.
It does not expose a documented conversion from BLE bytes to those values in
this repository. Do not copy Mendi's protobuf field map, ambient subtraction,
or BLE UUIDs into a MUSE client.

## Python example: consume SDK-equivalent exported CSV

The following example demonstrates a downstream export boundary: parse an
SDK-produced CSV, validate required long-channel measurements, and estimate
sampling rate from timestamps. It does **not** connect to MUSE over BLE.

```python
import csv
import math
from pathlib import Path

REQUIRED = (
    "OPTICS_LONG_LEFT_730",
    "OPTICS_LONG_LEFT_850",
    "OPTICS_LONG_RIGHT_730",
    "OPTICS_LONG_RIGHT_850",
)


def read_muse_optics(path: str | Path) -> tuple[list[float], dict[str, list[float]], float]:
    with open(path, newline="", encoding="utf-8-sig") as file:
        reader = csv.DictReader(file)
        headers = set(reader.fieldnames or ())
        missing = [name for name in REQUIRED if name not in headers]
        if missing:
            raise ValueError(f"missing MUSE optics columns: {', '.join(missing)}")
        if "time" not in headers:
            raise ValueError("MUSE optics CSV needs a 'time' column")

        times: list[float] = []
        channels = {name: [] for name in REQUIRED}
        for line, row in enumerate(reader, start=2):
            try:
                time = float(row["time"])
                values = {name: float(row[name]) for name in REQUIRED}
            except (TypeError, ValueError, KeyError) as error:
                raise ValueError(f"invalid numeric value on CSV line {line}") from error
            if not math.isfinite(time) or not all(map(math.isfinite, values.values())):
                raise ValueError(f"non-finite sample on CSV line {line}")
            times.append(time)
            for name, value in values.items():
                channels[name].append(value)

    if len(times) < 2:
        raise ValueError("at least two timestamped samples are required")
    elapsed = times[-1] - times[0]
    if elapsed <= 0 or any(b <= a for a, b in zip(times, times[1:])):
        raise ValueError("timestamps must be strictly increasing")
    sample_rate_hz = (len(times) - 1) / elapsed
    return times, channels, sample_rate_hz


times, optical, sample_rate = read_muse_optics("optics.csv")
print(f"{len(times)} samples at approximately {sample_rate:.2f} Hz")
print("first left-long sample:",
      optical["OPTICS_LONG_LEFT_730"][0],
      optical["OPTICS_LONG_LEFT_850"][0])
```

The exact timestamp unit/epoch convention should be checked against the
MuseKit version that produced the file. The example assumes timestamps are
seconds and strictly increasing; adapt only after confirming the SDK contract.

## Information required to implement MUSE BLE independently

Ask MuseKit maintainers or the hardware/vendor team for, and verify against the
target firmware:

1. Supported model/firmware identifiers and peripheral discovery strategy.
2. Service and characteristic UUIDs, properties, and security requirements.
3. Connection, pairing/authentication, initialization, start, stop, and
   reconnect sequences, including exact writes and response behavior.
4. Notification framing: MTU/fragmentation, sequence counters, timestamps,
   checksums, byte order, signedness, scaling, and field-to-optode mapping.
5. Calibration/ambient handling and validity/saturation flags.
6. Expected sample rates and how clocks/timestamps are synchronized across
   channels.
7. Known-good captures and expected decoded output for regression tests.

The MuseKit source and tests are the reference for transport and decoding;
use captured BLE notifications to build an independent regression corpus.
The CSV example is useful for cross-implementation analysis tests, but it does
not replace BLE implementation validation.
