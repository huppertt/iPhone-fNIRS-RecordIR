//
//  MuseSampleDecoder.swift
//  MuseKit
//
//  Port of `_decode_accgyro_data` / `_decode_battery_data` / `_decode_eeg_data` /
//  `_decode_optics_data` (and their `_bytes_to_bits` / `_extract_packed_int` helpers) from
//  `OpenMuse/OpenMuse/decode.py`.
//

import Foundation

enum MuseSampleDecoder {
    /// Decodes ACCGYRO data (36 bytes -> 3 samples x 6 channels: ACC_X/Y/Z, GYRO_X/Y/Z).
    static func decodeAccGyro(_ dataBytes: Data) -> [[Float]]? {
        let bytes = [UInt8](dataBytes)
        guard bytes.count >= 36 else { return nil }

        var samples: [[Float]] = []
        samples.reserveCapacity(3)
        for sampleIdx in 0..<3 {
            var row = [Float](repeating: 0, count: 6)
            for channelIdx in 0..<6 {
                let byteOffset = (sampleIdx * 6 + channelIdx) * 2
                let raw = Int16(bitPattern: UInt16(bytes[byteOffset]) | (UInt16(bytes[byteOffset + 1]) << 8))
                let scale = channelIdx < 3 ? MuseScale.accel : MuseScale.gyro
                row[channelIdx] = Float(raw) * scale
            }
            samples.append(row)
        }
        return samples
    }

    /// Decodes Battery data (little-endian state-of-charge / 256, already in percent).
    static func decodeBattery(_ dataBytes: Data) -> Float? {
        let bytes = [UInt8](dataBytes)
        guard bytes.count >= 2 else { return nil }
        let rawSOC = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)
        return Float(rawSOC) / 256.0
    }

    /// Decodes EEG data (14-bit packed values).
    /// EEG4: 4 samples x 4 channels = 28 bytes. EEG8: 2 samples x 8 channels = 28 bytes.
    static func decodeEEG(_ dataBytes: Data, nChannels: Int) -> [[Float]]? {
        let bytes = [UInt8](dataBytes)
        guard bytes.count >= 28 else { return nil }

        let nSamples = nChannels == 4 ? 4 : 2
        let bits = bytesToBits(bytes, count: 28)

        var samples: [[Float]] = []
        samples.reserveCapacity(nSamples)
        for sampleIdx in 0..<nSamples {
            var row = [Float](repeating: 0, count: nChannels)
            for channelIdx in 0..<nChannels {
                let bitStart = (sampleIdx * nChannels + channelIdx) * 14
                let intValue = extractPackedInt(bits, bitStart: bitStart, bitWidth: 14)
                row[channelIdx] = Float(intValue) * MuseScale.eeg
            }
            samples.append(row)
        }
        return samples
    }

    /// Decodes Optics data (20-bit packed values). Channel/sample counts depend on the active
    /// preset: Optics4 = 3 samples x 4 channels (30 bytes), Optics8 = 2 samples x 8 channels
    /// (40 bytes), Optics16 = 1 sample x 16 channels (40 bytes).
    static func decodeOptics(_ dataBytes: Data, nChannels: Int) -> [[Float]]? {
        let nSamples: Int
        let bytesNeeded: Int
        switch nChannels {
        case 4: nSamples = 3; bytesNeeded = 30
        case 8: nSamples = 2; bytesNeeded = 40
        case 16: nSamples = 1; bytesNeeded = 40
        default: return nil
        }

        let bytes = [UInt8](dataBytes)
        guard bytes.count >= bytesNeeded else { return nil }

        let bits = bytesToBits(bytes, count: bytesNeeded)

        var samples: [[Float]] = []
        samples.reserveCapacity(nSamples)
        for sampleIdx in 0..<nSamples {
            var row = [Float](repeating: 0, count: nChannels)
            for channelIdx in 0..<nChannels {
                let bitStart = (sampleIdx * nChannels + channelIdx) * 20
                let intValue = extractPackedInt(bits, bitStart: bitStart, bitWidth: 20)
                row[channelIdx] = Float(intValue) * MuseScale.optics
            }
            samples.append(row)
        }
        return samples
    }

    /// Converts bytes to an LSB-first bit array (`_bytes_to_bits`).
    private static func bytesToBits(_ bytes: [UInt8], count: Int) -> [UInt8] {
        var bits = [UInt8]()
        bits.reserveCapacity(count * 8)
        for byte in bytes.prefix(count) {
            for bitPos in 0..<8 {
                bits.append((byte >> bitPos) & 1)
            }
        }
        return bits
    }

    /// Extracts an integer from an LSB-first bit array (`_extract_packed_int`).
    private static func extractPackedInt(_ bits: [UInt8], bitStart: Int, bitWidth: Int) -> Int {
        var value = 0
        for bitIdx in 0..<bitWidth where bits[bitStart + bitIdx] != 0 {
            value |= (1 << bitIdx)
        }
        return value
    }
}
