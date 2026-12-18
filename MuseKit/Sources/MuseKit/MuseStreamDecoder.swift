//
//  MuseStreamDecoder.swift
//  MuseKit
//
//  Ties packet parsing (`MusePacketParser`), numeric decoding (`MuseSampleDecoder`), and
//  per-sensor-type timestamping together into a single incremental, streaming decoder: feed it
//  each raw BLE characteristic notification as it arrives and get back timestamped,
//  human-readable samples for EEG, Optics, Accel/Gyro, and Battery.
//
//  The timestamping logic (32-bit device-clock wraparound handling, monotonic sample counting)
//  is a port of `make_timestamps` from `OpenMuse/OpenMuse/decode.py`, adapted for incremental/
//  streaming use (the Python version processes a whole recorded file at once and globally sorts
//  all subpackets first; here we process one BLE notification at a time, in arrival order, which
//  CoreBluetooth already guarantees is delivered in-order per characteristic).
//
//  Wall-clock anchoring:
//  ----------------------
//  Unlike the offline Python tool (which anchors each sensor stream's timestamps to 0.0, i.e.
//  relative to that stream's own first sample, for later use with LSL), this streaming decoder
//  anchors each sensor type's timestamps to the wall-clock time (`Date`) at which its very first
//  sample arrived, then advances them using the same high-precision device-tick math. This makes
//  `MuseTimestampedSample.time` directly comparable (in Unix epoch seconds) across EEG/Optics/
//  Accel-Gyro and against wall-clock-timestamped event marks, which matters for this app's use
//  case of aligning task events with recorded data.
//

import Foundation

/// One decoded, timestamped sample for a single sensor type (one row of what would be a CSV
/// line: a timestamp plus one value per channel).
public struct MuseTimestampedSample {
    /// Unix epoch seconds (wall-clock anchored -- see file-level documentation above).
    public let time: Double
    public let values: [Float]

    public init(time: Double, values: [Float]) {
        self.time = time
        self.values = values
    }
}

/// A batch of newly decoded samples of one sensor type, produced by a single call to
/// `MuseStreamDecoder.decode(messageData:receivedAt:)`.
public struct MuseDecodedBatch {
    public let sensorType: MuseSensorType
    public let channelLabels: [String]
    public let samples: [MuseTimestampedSample]

    public init(sensorType: MuseSensorType, channelLabels: [String], samples: [MuseTimestampedSample]) {
        self.sensorType = sensorType
        self.channelLabels = channelLabels
        self.samples = samples
    }
}

/// Per-sensor-type rolling timestamp state, mirroring the wraparound/monotonicity logic in
/// `make_timestamps`.
private final class MuseChannelTimestamper {
    private var wrapOffset: UInt64 = 0
    private var lastAbsTick: UInt64?
    private var baseTick: UInt64?
    private var baseWallClockEpoch: Double?
    private var sampleCounter: Int = 0

    /// Computes wall-clock timestamps for `nSamples` consecutive samples arriving in one
    /// subpacket with device-clock tick `rawTick` and nominal sampling rate `samplingRate`.
    func timestamps(rawTick: UInt32, nSamples: Int, samplingRate: Double, receivedAt: Date) -> [Double] {
        let clockMod: UInt64 = 1 << 32
        let raw = UInt64(rawTick)

        guard let previousAbsTick = lastAbsTick, let anchorTick = baseTick, let anchorEpoch = baseWallClockEpoch else {
            // First sample for this sensor type: anchor both the tick counter and the wall clock.
            baseTick = raw
            baseWallClockEpoch = receivedAt.timeIntervalSince1970
            lastAbsTick = raw
            sampleCounter = nSamples
            return (0..<nSamples).map { receivedAt.timeIntervalSince1970 + Double($0) / samplingRate }
        }

        let prevRawTick = previousAbsTick % clockMod
        var absTick: UInt64

        if raw < prevRawTick {
            if (prevRawTick - raw) > (clockMod / 2) {
                // Large backward jump: genuine 32-bit clock wraparound.
                wrapOffset += clockMod
                absTick = raw + wrapOffset
            } else {
                // Small backward jump: timing jitter/reordering -- hold time steady.
                absTick = previousAbsTick
            }
        } else {
            absTick = raw + wrapOffset
            if absTick < previousAbsTick {
                absTick = previousAbsTick
            }
        }

        lastAbsTick = absTick

        let tickDiff = absTick >= anchorTick ? Double(absTick - anchorTick) : -Double(anchorTick - absTick)
        let timeDiff = tickDiff / museProtocolDeviceClockHz
        var relativeSamples = Int((timeDiff * samplingRate).rounded())
        if relativeSamples < sampleCounter {
            relativeSamples = sampleCounter
        }

        let times = (0..<nSamples).map {
            anchorEpoch + Double(relativeSamples + $0) / samplingRate
        }
        sampleCounter = relativeSamples + nSamples
        return times
    }
}

/// Incremental decoder for a single Muse device's data stream. Create one instance per connected
/// device/recording session; feed it every raw BLE characteristic notification in arrival order.
public final class MuseStreamDecoder {
    private var timestampers: [MuseSensorType: MuseChannelTimestamper] = [:]

    public init() {}

    /// Resets all per-sensor-type timestamping state, e.g. when starting a new recording.
    public func reset() {
        timestampers.removeAll()
    }

    /// Decodes one raw BLE characteristic notification payload into timestamped samples, grouped
    /// by sensor type. Returns an empty array if the message contains no decodable data (e.g. a
    /// control acknowledgement, or an as-yet-unsupported packet type).
    public func decode(messageData: Data, receivedAt: Date = Date()) -> [MuseDecodedBatch] {
        var samplesByType: [MuseSensorType: (labels: [String], samples: [MuseTimestampedSample])] = [:]

        for packet in MusePacketParser.parsePackets(payload: messageData) {
            for subpacket in MusePacketParser.parseSubpackets(of: packet) {
                guard subpacket.sensorType != .unknown else { continue }
                guard let config = MuseSensorConfigTable.sensors[subpacket.tagByte] else { continue }

                guard let rows = decodeRows(subpacket: subpacket, config: config) else { continue }

                let timestamper = timestampers[subpacket.sensorType] ?? {
                    let newTimestamper = MuseChannelTimestamper()
                    timestampers[subpacket.sensorType] = newTimestamper
                    return newTimestamper
                }()

                let times = timestamper.timestamps(
                    rawTick: packet.pktTimeRaw,
                    nSamples: rows.count,
                    samplingRate: config.rate,
                    receivedAt: receivedAt
                )

                let labels = channelLabels(for: subpacket.sensorType, nChannels: config.nChannels)
                var entry = samplesByType[subpacket.sensorType] ?? (labels, [])
                for (index, row) in rows.enumerated() {
                    entry.samples.append(MuseTimestampedSample(time: times[index], values: row))
                }
                samplesByType[subpacket.sensorType] = entry
            }
        }

        return samplesByType.map { sensorType, entry in
            MuseDecodedBatch(sensorType: sensorType, channelLabels: entry.labels, samples: entry.samples)
        }
    }

    private func decodeRows(subpacket: MuseRawSubpacket, config: MuseSensorConfig) -> [[Float]]? {
        switch subpacket.sensorType {
        case .eeg:
            return MuseSampleDecoder.decodeEEG(subpacket.dataBytes, nChannels: config.nChannels)
        case .optics:
            return MuseSampleDecoder.decodeOptics(subpacket.dataBytes, nChannels: config.nChannels)
        case .accGyro:
            return MuseSampleDecoder.decodeAccGyro(subpacket.dataBytes)
        case .battery:
            guard let value = MuseSampleDecoder.decodeBattery(subpacket.dataBytes) else { return nil }
            return [[value]]
        case .unknown:
            return nil
        }
    }

    private func channelLabels(for sensorType: MuseSensorType, nChannels: Int) -> [String] {
        switch sensorType {
        case .eeg:
            return MuseChannelLabels.selectEEG(count: nChannels)
        case .optics:
            return MuseChannelLabels.selectOptics(count: nChannels)
        case .accGyro:
            return MuseChannelLabels.accGyro
        case .battery:
            return MuseChannelLabels.battery
        case .unknown:
            return []
        }
    }
}
