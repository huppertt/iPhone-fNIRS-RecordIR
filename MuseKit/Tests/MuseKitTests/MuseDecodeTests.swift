import XCTest
@testable import MuseKit

final class MuseDecodeTests: XCTestCase {

    // MARK: - Helpers to build synthetic raw packets

    /// Builds one 14-byte packet header + `data`, mirroring the layout parsed by
    /// `MusePacketParser.parsePackets`.
    private func buildPacket(pktIndex: UInt8, pktTimeRaw: UInt32, pktID: UInt8, data: Data) -> Data {
        var bytes = [UInt8](repeating: 0, count: 14)
        bytes[0] = UInt8(14 + data.count)
        bytes[1] = pktIndex
        bytes[2] = UInt8(pktTimeRaw & 0xFF)
        bytes[3] = UInt8((pktTimeRaw >> 8) & 0xFF)
        bytes[4] = UInt8((pktTimeRaw >> 16) & 0xFF)
        bytes[5] = UInt8((pktTimeRaw >> 24) & 0xFF)
        bytes[9] = pktID
        var packet = Data(bytes)
        packet.append(data)
        return packet
    }

    /// LSB-first packs `values` (each `bitWidth` bits) into bytes, the inverse of
    /// `MuseSampleDecoder`'s private `_extract_packed_int`/`bytesToBits`, used here purely as an
    /// independent test fixture generator.
    private func packBits(values: [Int], bitWidth: Int, totalBytes: Int) -> Data {
        var bits = [UInt8](repeating: 0, count: totalBytes * 8)
        for (valueIndex, value) in values.enumerated() {
            let bitStart = valueIndex * bitWidth
            for bitIdx in 0..<bitWidth {
                if (value >> bitIdx) & 1 != 0 {
                    bits[bitStart + bitIdx] = 1
                }
            }
        }
        var bytes = [UInt8](repeating: 0, count: totalBytes)
        for byteIndex in 0..<totalBytes {
            var byte: UInt8 = 0
            for bitPos in 0..<8 {
                if bits[byteIndex * 8 + bitPos] != 0 {
                    byte |= (1 << bitPos)
                }
            }
            bytes[byteIndex] = byte
        }
        return Data(bytes)
    }

    // MARK: - ACCGYRO

    func testDecodeAccGyroRoundTrip() throws {
        let samplesRaw: [[Int16]] = [
            [100, -100, 200, 300, -300, 400],
            [150, -150, 250, 350, -350, 450],
            [175, -175, 275, 375, -375, 475],
        ]
        var dataBytes = [UInt8]()
        for sample in samplesRaw {
            for value in sample {
                let unsigned = UInt16(bitPattern: value)
                dataBytes.append(UInt8(unsigned & 0xFF))
                dataBytes.append(UInt8((unsigned >> 8) & 0xFF))
            }
        }
        XCTAssertEqual(dataBytes.count, 36)

        let decoded = try XCTUnwrap(MuseSampleDecoder.decodeAccGyro(Data(dataBytes)))
        XCTAssertEqual(decoded.count, 3)
        for (sampleIdx, sample) in samplesRaw.enumerated() {
            for (channelIdx, raw) in sample.enumerated() {
                let scale = channelIdx < 3 ? MuseScale.accel : MuseScale.gyro
                let expected = Float(raw) * scale
                XCTAssertEqual(decoded[sampleIdx][channelIdx], expected, accuracy: 1e-9)
            }
        }
    }

    // MARK: - Battery

    func testStandardBatteryLevel() {
        for value: UInt8 in [0, 80, 100] {
            XCTAssertEqual(MuseBLE.decodeBatteryLevel(Data([value])), Double(value))
        }
        XCTAssertNil(MuseBLE.decodeBatteryLevel(Data()))
        XCTAssertNil(MuseBLE.decodeBatteryLevel(Data([101])))
        XCTAssertNil(MuseBLE.decodeBatteryLevel(Data([80, 0])))
    }

    func testControlBatteryReassemblesFragmentedStatus() {
        var decoder = MuseBLE.MuseControlBatteryDecoder()
        XCTAssertNil(decoder.append(Data(#"{"bp":9"#.utf8)))
        XCTAssertEqual(decoder.append(Data(#"0.5,"fw":"1"}"#.utf8)), 90.5)
        XCTAssertNil(decoder.append(Data(#"{"fw":"1"}"#.utf8)))
    }

    func testControlBatteryAcceptsLengthPrefixedNotifications() {
        var decoder = MuseBLE.MuseControlBatteryDecoder()
        let first = Data(#"{"bp":"#.utf8)
        let second = Data("80}".utf8)
        XCTAssertNil(decoder.append(Data([UInt8(first.count)]) + first))
        XCTAssertEqual(decoder.append(Data([UInt8(second.count)]) + second), 80)
    }

    func testControlBatteryRejectsOutOfRangeValuesAndHandlesMultipleReplies() {
        var decoder = MuseBLE.MuseControlBatteryDecoder()
        XCTAssertNil(decoder.append(Data(#"{"bp":101}"#.utf8)))
        XCTAssertNil(decoder.append(Data(#"{"bp":-1}"#.utf8)))
        XCTAssertEqual(decoder.append(Data(#"{"bp":0}{"bp":100}"#.utf8)), 100)
    }

    func testDecodeBattery() throws {
        // raw SOC = 80 -> 80/256 = 0.3125
        let data = Data([80, 0])
        let percent = try XCTUnwrap(MuseSampleDecoder.decodeBattery(data))
        XCTAssertEqual(percent, 80.0 / 256.0, accuracy: 1e-6)
    }

    func testDecodeBatteryUsesPercentNotFraction() throws {
        for expected: UInt16 in [0, 15, 17, 80, 100] {
            let raw = expected * 256
            let data = Data([UInt8(raw & 0xFF), UInt8(raw >> 8)])
            XCTAssertEqual(try XCTUnwrap(MuseSampleDecoder.decodeBattery(data)), Float(expected))
        }
    }

    func testStreamedBatteryUsesPercentageUnits() throws {
        // 80% is represented as 80 * 256, not as 0.8 * 256.
        let percent = try XCTUnwrap(MuseSampleDecoder.decodeBattery(Data([0x00, 0x50])))
        XCTAssertEqual(percent, 80)
    }

    // MARK: - EEG (14-bit packed)

    func testDecodeEEG4RoundTrip() throws {
        // EEG4: 4 samples x 4 channels, 14-bit values, 28 bytes total.
        let maxValue = (1 << 14) - 1
        var values: [Int] = []
        for i in 0..<16 { values.append((i * 977) % (maxValue + 1)) }

        let data = packBits(values: values, bitWidth: 14, totalBytes: 28)
        let decoded = try XCTUnwrap(MuseSampleDecoder.decodeEEG(data, nChannels: 4))
        XCTAssertEqual(decoded.count, 4)

        var flatIndex = 0
        for sample in decoded {
            XCTAssertEqual(sample.count, 4)
            for value in sample {
                let expected = Float(values[flatIndex]) * MuseScale.eeg
                XCTAssertEqual(value, expected, accuracy: 1e-4)
                flatIndex += 1
            }
        }
    }

    // MARK: - Optics (20-bit packed)

    func testDecodeOptics4RoundTrip() throws {
        // Optics4: 3 samples x 4 channels, 20-bit values, 30 bytes total.
        let maxValue = (1 << 20) - 1
        var values: [Int] = []
        for i in 0..<12 { values.append((i * 52301) % (maxValue + 1)) }

        let data = packBits(values: values, bitWidth: 20, totalBytes: 30)
        let decoded = try XCTUnwrap(MuseSampleDecoder.decodeOptics(data, nChannels: 4))
        XCTAssertEqual(decoded.count, 3)

        var flatIndex = 0
        for sample in decoded {
            XCTAssertEqual(sample.count, 4)
            for value in sample {
                let expected = Float(values[flatIndex]) * MuseScale.optics
                XCTAssertEqual(value, expected, accuracy: 1e-6)
                flatIndex += 1
            }
        }
    }

    // MARK: - Optics16 (preset p1041) physical channel mapping

    /// Locks in the corrected Optics16 channel label ordering (see `MuseOptics16Wavelength`):
    /// 4 blocks of 4 raw channels, one block per "color" (`[block0, block1, block2, block3]`),
    /// each block ordered `[SHORT_LEFT, SHORT_RIGHT, LONG_LEFT, LONG_RIGHT]`. This must stay in
    /// sync with `OPTICS16_BLOCK_WAVELENGTH_NM`/`OPTICS16_RAW_COLUMNS` in `Example_fNIRS.ipynb`.
    func testSelectOptics16UsesCorrectedPhysicalLabels() {
        let labels = MuseChannelLabels.selectOptics(count: 16)
        XCTAssertEqual(labels, [
            "OPTICS_SHORT_LEFT_660", "OPTICS_SHORT_RIGHT_660", "OPTICS_LONG_LEFT_660", "OPTICS_LONG_RIGHT_660",
            "OPTICS_SHORT_LEFT_AMB", "OPTICS_SHORT_RIGHT_AMB", "OPTICS_LONG_LEFT_AMB", "OPTICS_LONG_RIGHT_AMB",
            "OPTICS_SHORT_LEFT_850", "OPTICS_SHORT_RIGHT_850", "OPTICS_LONG_LEFT_850", "OPTICS_LONG_RIGHT_850",
            "OPTICS_SHORT_LEFT_730", "OPTICS_SHORT_RIGHT_730", "OPTICS_LONG_LEFT_730", "OPTICS_LONG_RIGHT_730",
        ])
    }

    /// The 8- and 4-channel presets' raw layouts remain unvalidated, so they should still fall
    /// back to OpenMuse's original (known-mislabeled-for-p1041, unconfirmed-for-these-presets)
    /// naming rather than silently reusing the Optics16 physical labels.
    func testSelectOpticsUnvalidatedPresetsFallBackToLegacyLabels() {
        XCTAssertEqual(MuseChannelLabels.selectOptics(count: 8), Array(MuseChannelLabels.optics.prefix(8)))
        XCTAssertEqual(MuseChannelLabels.selectOptics(count: 4), Array(MuseChannelLabels.optics[4..<8]))
    }

    // MARK: - End-to-end packet parsing + stream decoding

    func testStreamDecoderEndToEndAccGyro() throws {
        var dataBytes = [UInt8]()
        for _ in 0..<3 {
            for _ in 0..<6 {
                dataBytes.append(0)
                dataBytes.append(0)
            }
        }
        let message = buildPacket(pktIndex: 0, pktTimeRaw: 1000, pktID: 0x47, data: Data(dataBytes))

        let decoder = MuseStreamDecoder()
        let receivedAt = Date()
        let batches = decoder.decode(messageData: message, receivedAt: receivedAt)

        XCTAssertEqual(batches.count, 1)
        let batch = try XCTUnwrap(batches.first)
        XCTAssertEqual(batch.sensorType, .accGyro)
        XCTAssertEqual(batch.channelLabels, MuseChannelLabels.accGyro)
        XCTAssertEqual(batch.samples.count, 3)

        // First sample of the very first message for a sensor type is anchored to receivedAt.
        XCTAssertEqual(batch.samples[0].time, receivedAt.timeIntervalSince1970, accuracy: 1e-6)
        // Subsequent samples within the same subpacket are spaced at the nominal 52 Hz rate.
        XCTAssertEqual(
            batch.samples[1].time - batch.samples[0].time,
            1.0 / 52.0,
            accuracy: 1e-6
        )
    }

    func testStreamDecoderSkipsUnknownPacket() {
        // TAG 0x53 ("Unknown") should be parsed as a packet but never produce decoded samples.
        let data = Data(repeating: 0, count: 24)
        let message = buildPacket(pktIndex: 0, pktTimeRaw: 0, pktID: 0x53, data: data)
        let decoder = MuseStreamDecoder()
        let batches = decoder.decode(messageData: message)
        XCTAssertTrue(batches.isEmpty)
    }

    // MARK: - Command encoding

    func testEncodeCommand() {
        let encoded = MuseBLE.encodeCommand("h")
        XCTAssertEqual(encoded, Data([2, UInt8(ascii: "h"), UInt8(ascii: "\n")]))
    }
}
