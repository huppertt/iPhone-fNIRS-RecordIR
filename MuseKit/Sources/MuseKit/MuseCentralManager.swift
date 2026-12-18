//
//  MuseCentralManager.swift
//  MuseKit
//
//  CoreBluetooth client for the Muse S Athena headset.
//
//  This mirrors the BLE protocol implemented in the OpenMuse Python package
//  (OpenMuse/OpenMuse/muse.py): the same characteristic UUIDs, command encoding,
//  and device handshake/preset/start sequence are used here so that recordings
//  made by this app are compatible with OpenMuse.decode_rawdata()'s per-sensor-type shape
//  (this manager decodes on-device rather than recording raw GATT hex, see
//  `MuseStreamDecoder`/`MuseRecordingWriter`).
//

import Foundation
import Combine
import CoreBluetooth

/// Owns the CoreBluetooth session for a single Muse S device: scanning, connecting,
/// the (currently pass-through) signal-quality check, and decoded-data recording to disk.
///
/// Recorded data is written as one CSV per sensor modality (`eeg.csv`, `optics.csv`,
/// `accgyro.csv`, `battery.csv`) plus `events.tsv` for event marks, inside a per-session
/// subdirectory of `MuseManager.recordingsDirectory()` -- see `MuseRecordingWriter`.
public final class MuseManager: NSObject, ObservableObject {
    @Published public private(set) var discoveredDevices: [MuseDevice] = []
    @Published public private(set) var connectionState: MuseConnectionState = .idle
    @Published public private(set) var connectedDeviceName: String?
    @Published public private(set) var isRecording = false
    @Published public private(set) var lastRecordingURL: URL?

    /// Battery level (0-100) from standard GATT Battery Level, Muse control status ("bp"),
    /// or streamed status packets. `nil` until a valid reading arrives on this connection.
    @Published public private(set) var batteryPercent: Double?
    @Published public private(set) var controlBatteryPercent: Double?
    @Published public private(set) var streamedBatteryPercent: Double?

    /// Result of the most recently completed "Check Signals" run: per-channel fNIRS SCI plus
    /// the (currently placeholder) EEG quality result. `nil` before any check has completed.
    @Published public private(set) var lastSignalQualityReport: MuseSignalQualityReport?

    /// Whether the real-time EEG/fNIRS/accelerometer processing pipeline
    /// (`MuseRealtimeProcessor`) runs while recording. When `false`, only raw data is written to
    /// disk (see `MuseRecordingWriter`) and the live-preview arrays below simply stay empty. Set
    /// automatically from the active task's `MuseTaskConfiguration.enableRealtimeProcessing` at
    /// the start of `startRecording(taskName:configuration:)` -- can still be overridden
    /// manually beforehand (e.g. for a quick app-wide toggle in a debug build) since
    /// `startRecording` only writes it, never reads a caller-set value first.
    public var isRealtimeProcessingEnabled = true

    /// Real-time (~4Hz) fNIRS HbO2/HbR, EEG band-power, and accelerometer samples produced
    /// during the current/most recent recording by `MuseRealtimeProcessor` -- consumed by
    /// `LiveNeuroFeedbackView`'s plots. Bounded to the last `realtimeBufferMaxSeconds` seconds.
    @Published public private(set) var fnirsRealtimeSamples: [MuseFNIRSRealtimeSample] = []
    @Published public private(set) var eegBandPowerSamples: [MuseEEGBandPowerSample] = []
    @Published public private(set) var accelRealtimeSamples: [MuseAccelRealtimeSample] = []
    /// Real-time (~4Hz) event design-matrix samples (one 0/1 value per
    /// `MuseTaskConfiguration.expectedEvents` name) produced by `MuseRealtimeProcessor` --
    /// consumed by `LiveNeuroFeedbackView`'s 4th plot. Ticked by a dedicated timer (see
    /// `startRecording`/`stopRecording`) independent of any sensor's own sample rate, so it keeps
    /// advancing even if every data modality is disabled for a task.
    @Published public private(set) var eventRegressorSamples: [MuseEventRegressorSample] = []

    /// Real-time GLM (`MuseKalmanGLMProcessor`) output, ticked in lockstep with
    /// `eventRegressorSamples` right after each event-regressor tick -- only non-empty when the
    /// task has `expectedEvents` (a GLM needs at least one task-condition regressor).
    @Published public private(set) var glmSamples: [MuseGLMSample] = []

    /// The active task's configuration (from its JSON sidecar, or `.default` if none/missing),
    /// set by `startRecording(taskName:configuration:)`. Drives per-modality recording/
    /// processing gating and the event design matrix's expected names.
    public private(set) var activeTaskConfiguration: MuseTaskConfiguration = .default

    /// Gates the "Run Tasks" button: true once a device is connected and has passed
    /// the signal check.
    public var isDeviceReady: Bool {
        if case .ready = connectionState { return true }
        return false
    }

    private var centralManager: CBCentralManager!
    private var connectedPeripheral: CBPeripheral?
    private var controlCharacteristic: CBCharacteristic?
    private var controlBatteryDecoder = MuseBLE.MuseControlBatteryDecoder()
    private var dataCharacteristics: [CBUUID: CBCharacteristic] = [:]
    private var seenPeripheralIDs: Set<UUID> = []
    private var scanRequested = false
    private var standardBatteryPercent: Double?

    private let streamDecoder = MuseStreamDecoder()
    private var recordingWriter: MuseRecordingWriter?

    private let realtimeProcessor = MuseRealtimeProcessor()
    private let glmProcessor = MuseKalmanGLMProcessor()
    /// fNIRS calibration (baseline intensities + noise-weighted MBLL coefficients) computed from
    /// the most recently completed "Check Signals" run -- see `finishSignalCheck()`. `nil` until
    /// a check has completed; the real-time processor simply won't emit fNIRS samples until then.
    private var fnirsCalibration: MuseFNIRSCalibration?
    /// How much real-time history to retain for the live plots.
    private let realtimeBufferMaxSeconds: Double = 300

    private var signalCheckTimer: Timer?
    private var signalCheckCompletion: ((Bool) -> Void)?
    private var signalCheckPacketCount = 0

    /// Drives `realtimeProcessor.tickEventRegressor(at:)` at ~4Hz using wall-clock time,
    /// independent of `didUpdateValueFor` sensor callbacks -- since any/all data modalities can
    /// be disabled per-task, the event regressor can't piggyback on a sensor's own decimation
    /// counter without risking it never firing.
    private var eventRegressorTimer: Timer?
    private var recordingStartTime: Date?

    /// Whether Muse sample data is currently being retained (written to disk + fed to the real-
    /// time pipeline). `false` from the moment `startRecording` begins streaming until this
    /// task's **StartMUSE** Component fires (see `recordEvent`/`.startAcquisition`) -- data
    /// arriving before that point is decoded (so signal-check-style buffering elsewhere keeps
    /// working) but otherwise discarded, so a task's instructions/name-entry period never
    /// pollutes the saved files or the recording's time=0. Device streaming itself is never
    /// delayed by this gate, so there's no added communication latency once StartMUSE fires.
    private var isAcquisitionActive = false
    /// Wall-clock (Unix epoch seconds) timestamp of the first sample retained after acquisition
    /// becomes active, captured the first time `timeShifted(_:)` runs after `isAcquisitionActive`
    /// flips true. Subtracted from every subsequently-written/-processed sample's `time` so the
    /// saved data files' (and real-time pipeline's) time column reads `0` at that first sample.
    private var acquisitionTimeOffset: Double?

    /// Buffers of raw decoded optics/EEG/accelerometer samples collected while
    /// `isCheckingSignal` is true, fed into `MuseFNIRSQualityEstimator`/`MuseEEGQualityEstimator`/
    /// `MuseOrientationEstimator` once the check window ends. Not persisted -- this is separate
    /// from (and does not require) `recordingWriter`/`isRecording`.
    private var isCheckingSignal = false
    private var signalCheckOpticsTimes: [Double] = []
    private var signalCheckOpticsColumns: [String: [Float]] = [:]
    private var signalCheckEEGColumns: [String: [Float]] = [:]
    private var signalCheckAccZ: [Float] = []

    public override init() {
        super.init()
        centralManager = CBCentralManager(delegate: self, queue: nil)
        realtimeProcessor.onFNIRSSample = { [weak self] sample in
            self?.appendFNIRSSample(sample)
            self?.glmProcessor.ingestFNIRS(sample)
        }
        realtimeProcessor.onEEGBandPowerSample = { [weak self] sample in
            self?.appendEEGBandPowerSample(sample)
            self?.glmProcessor.ingestEEG(sample)
        }
        realtimeProcessor.onAccelSample = { [weak self] sample in self?.appendAccelSample(sample) }
        realtimeProcessor.onEventRegressorSample = { [weak self] sample in self?.appendEventRegressorSample(sample) }
        glmProcessor.onSample = { [weak self] sample in self?.appendGLMSample(sample) }
    }

    // MARK: Scanning

    /// Retains a scan request while Bluetooth initializes. An already-connected headset
    /// remains available without disconnecting it merely to rediscover its advertisement.
    public func startScanning() {
        guard connectedDeviceName == nil, !isRecording, connectionState != .connecting else { return }
        if connectedPeripheral != nil { disconnect() }
        scanRequested = true
        discoveredDevices = []
        seenPeripheralIDs = []
        connectionState = .scanning
        beginRequestedScan()
    }

    private func beginRequestedScan() {
        guard scanRequested else { return }
        if centralManager.state == .unknown || centralManager.state == .resetting { return }
        guard centralManager.state == .poweredOn else {
            connectionState = .failed("Bluetooth is not available. Make sure Bluetooth is turned on.")
            return
        }
        connectionState = .scanning
        centralManager.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    public func stopScanning() {
        scanRequested = false
        centralManager.stopScan()
        if connectionState == .scanning { connectionState = .idle }
    }

    // MARK: Connect / disconnect

    /// Connects to `device`. Always requires a fresh "Check Signals" run before `.ready` --
    /// any previous session's result is discarded so the app never assumes a just-connected
    /// device is still positioned/making contact the way it was during an earlier session.
    public func connect(to device: MuseDevice) {
        stopScanning()
        connectionState = .connecting
        batteryPercent = nil
        controlBatteryPercent = nil
        streamedBatteryPercent = nil
        standardBatteryPercent = nil
        controlBatteryDecoder = MuseBLE.MuseControlBatteryDecoder()
        connectedPeripheral = device.peripheral
        device.peripheral.delegate = self
        lastSignalQualityReport = nil
        fnirsCalibration = nil
        centralManager.connect(device.peripheral, options: nil)
    }

    public func disconnect() {
        if let peripheral = connectedPeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }
        stopRecording()
        signalCheckTimer?.invalidate()
        signalCheckTimer = nil
        isCheckingSignal = false
        connectedPeripheral = nil
        controlCharacteristic = nil
        dataCharacteristics = [:]
        connectedDeviceName = nil
        batteryPercent = nil
        controlBatteryPercent = nil
        streamedBatteryPercent = nil
        standardBatteryPercent = nil
        // Discard any prior signal-quality result (and the fNIRS calibration derived from it) --
        // reconnecting (even to the same physical device) must never let the app assume the
        // headset is still worn/positioned/calibrated the way it was during an earlier session,
        // so the next connection always requires a fresh "Check Signals" run.
        lastSignalQualityReport = nil
        fnirsCalibration = nil
        connectionState = .idle
    }

    // MARK: Signal check

    /// Streams data for `duration` seconds, computes fNIRS channel quality (SCI, see
    /// `MuseFNIRSQualityEstimator`) and EEG channel quality + device orientation (see
    /// `MuseEEGQualityEstimator`/`MuseOrientationEstimator`) over the collected data, and
    /// reports the result via both `completion` and the published `lastSignalQualityReport`.
    /// On failure, `connectionState` returns to `.connected` (rather than `.failed`, which is
    /// reserved for connection errors) so the UI can show per-channel results/instructions and
    /// offer to check again without having to reconnect.
    public func runSignalCheck(duration: TimeInterval = 20, completion: @escaping (Bool) -> Void) {
        guard connectedPeripheral != nil else {
            completion(false)
            return
        }

        signalCheckPacketCount = 0
        signalCheckOpticsTimes = []
        signalCheckOpticsColumns = [:]
        signalCheckEEGColumns = [:]
        signalCheckAccZ = []
        isCheckingSignal = true
        lastSignalQualityReport = nil
        signalCheckCompletion = completion
        sendInitializationSequence(preset: MuseBLE.defaultPreset)

        var secondsRemaining = max(1, Int(duration))
        connectionState = .checkingSignal(secondsRemaining: secondsRemaining)

        signalCheckTimer?.invalidate()
        signalCheckTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            guard let self else { return }
            secondsRemaining -= 1
            if secondsRemaining <= 0 {
                timer.invalidate()
                self.finishSignalCheck()
            } else {
                self.connectionState = .checkingSignal(secondsRemaining: secondsRemaining)
            }
        }
    }

    private func finishSignalCheck() {
        sendHalt()
        isCheckingSignal = false

        let fnirsReport = MuseFNIRSQualityEstimator.evaluate(
            times: signalCheckOpticsTimes,
            columns: signalCheckOpticsColumns
        )
        // Derive the fNIRS calibration (baseline intensities + noise-weighted MBLL coefficients,
        // see `MuseFNIRSCalibrationEstimator`) from this same 20s window, for the real-time
        // processing pipeline to use once a task recording starts.
        fnirsCalibration = MuseFNIRSCalibrationEstimator.evaluate(
            times: signalCheckOpticsTimes,
            columns: signalCheckOpticsColumns
        )
        let isLikelyUpsideDown = MuseOrientationEstimator.evaluate(accZ: signalCheckAccZ) ?? false
        let eegReport = MuseEEGQualityEstimator.evaluate(
            columns: signalCheckEEGColumns,
            isLikelyUpsideDown: isLikelyUpsideDown
        ) ?? .placeholder
        let report = MuseSignalQualityReport(fnirs: fnirsReport, eeg: eegReport)
        lastSignalQualityReport = report

        let passed = report.passed
        connectionState = passed ? .ready : .connected
        let completion = signalCheckCompletion
        signalCheckCompletion = nil
        completion?(passed)
    }

    // MARK: Recording

    /// Starts (or restarts) device streaming and opens a new per-modality recording session for
    /// `taskName`, using `configuration` (from the task's JSON sidecar, or `.default` if none)
    /// to decide which modalities to record/process, whether real-time processing runs at all,
    /// and which event names drive the design matrix. Returns the session directory URL, or nil
    /// if no device is connected.
    ///
    /// Raw recording to disk for a given modality only happens if `configuration.record` enables
    /// it; the real-time preview pipeline (`MuseRealtimeProcessor`) additionally requires
    /// `configuration.enableRealtimeProcessing`.
    @discardableResult
    public func startRecording(taskName: String, configuration: MuseTaskConfiguration = .default) -> URL? {
        guard connectedPeripheral != nil else { return nil }

        activeTaskConfiguration = configuration

        streamDecoder.reset()
        let directory = MuseManager.recordingsDirectory()
        guard let writer = try? MuseRecordingWriter(baseDirectory: directory, sessionName: "Muse_\(taskName)") else {
            return nil
        }
        writer.enabledSensorTypes = configuration.record.enabledSensorTypes
        recordingWriter = writer
        lastRecordingURL = writer.sessionDirectoryURL
        isRecording = true

        fnirsRealtimeSamples = []
        eegBandPowerSamples = []
        accelRealtimeSamples = []
        eventRegressorSamples = []
        glmSamples = []
        isRealtimeProcessingEnabled = configuration.enableRealtimeProcessing
        if isRealtimeProcessingEnabled {
            realtimeProcessor.reset(
                calibration: fnirsCalibration,
                expectedEvents: configuration.expectedEvents,
                recordFlags: configuration.record
            )
            glmProcessor.reset(expectedEvents: configuration.expectedEvents, Q: configuration.glmQ)
        }

        recordingStartTime = Date()
        isAcquisitionActive = false
        acquisitionTimeOffset = nil
        eventRegressorTimer?.invalidate()
        if !configuration.expectedEvents.isEmpty {
            eventRegressorTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / MuseRealtimeProcessor.outputRateHz, repeats: true) { [weak self] _ in
                guard let self, let start = self.recordingStartTime else { return }
                let elapsed = Date().timeIntervalSince(start)
                self.realtimeProcessor.tickEventRegressor(at: elapsed)
                let eventValues = self.eventRegressorSamples.last?.values ?? [:]
                self.glmProcessor.tick(at: elapsed, eventValues: eventValues)
            }
        }

        sendInitializationSequence(preset: MuseBLE.defaultPreset)
        return writer.sessionDirectoryURL
    }

    /// Stops device streaming and closes the recording session's files.
    public func stopRecording() {
        guard isRecording else { return }
        sendHalt()
        eventRegressorTimer?.invalidate()
        eventRegressorTimer = nil
        recordingStartTime = nil
        isAcquisitionActive = false
        acquisitionTimeOffset = nil
        recordingWriter?.close()
        recordingWriter = nil
        isRecording = false
    }

    /// Appends a timestamped event mark (from the SBU_MUSE_Extension PsychoJS plugin's
    /// `museMarker` WKWebView bridge, see `PsychoPyTaskView.swift`) to the currently-recording
    /// session's `events.tsv` file, and -- if `label` matches one of
    /// `activeTaskConfiguration.expectedEvents` -- forwards it to the real-time event design
    /// matrix (`MuseRealtimeProcessor.markEventStart`/`markEventEnd`/`markEventDuration`).
    ///
    /// Timestamps are taken on receipt (same wall clock used for decoded sample timestamps)
    /// rather than trusting any timestamp supplied by the web view, keeping mark-to-data latency
    /// to whatever it takes the WKWebView JS -> native message dispatch to arrive (typically a
    /// few milliseconds, well within the ~100-200ms tolerance needed for fNIRS/EEG alignment).
    public func recordEvent(label: String, type: MuseEventMarkType = .plain) {
        guard isRecording else { return }
        let now = Date()
        recordingWriter?.recordEvent(label: label, type: type.logDescription, at: now)

        switch type {
        case .startAcquisition:
            beginMuseAcquisition()
            return
        case .stopAcquisition:
            endMuseAcquisition()
            return
        default:
            break
        }

        guard isRealtimeProcessingEnabled, let start = recordingStartTime else { return }
        let elapsed = now.timeIntervalSince(start)
        switch type {
        case .start: realtimeProcessor.markEventStart(label)
        case .end: realtimeProcessor.markEventEnd(label)
        case .duration(let seconds): realtimeProcessor.markEventDuration(label, durationSeconds: seconds, at: elapsed)
        case .plain, .startAcquisition, .stopAcquisition: break
        }
    }

    /// Called (via `recordEvent`) when this task's **StartMUSE** Component fires: flips the
    /// acquisition gate open so subsequent `didUpdateValueFor` batches start being written/
    /// processed. Data received before this point (e.g. during a task's instructions/name-entry
    /// screen) was decoded but discarded, so calling this doesn't itself need to touch the BLE
    /// stream -- it was already running.
    private func beginMuseAcquisition() {
        guard isRecording, !isAcquisitionActive else { return }
        isAcquisitionActive = true
        acquisitionTimeOffset = nil // set from the first retained sample's timestamp
    }

    /// Called (via `recordEvent`) when this task's **StopMUSE** Component fires: stops Muse data
    /// collection entirely, equivalent to the task ending.
    private func endMuseAcquisition() {
        stopRecording()
    }

    // MARK: Real-time processing preview buffers

    private func appendFNIRSSample(_ sample: MuseFNIRSRealtimeSample) {
        fnirsRealtimeSamples.append(sample)
        trimRealtimeBuffer(&fnirsRealtimeSamples)
    }

    private func appendEEGBandPowerSample(_ sample: MuseEEGBandPowerSample) {
        eegBandPowerSamples.append(sample)
        trimRealtimeBuffer(&eegBandPowerSamples)
    }

    private func appendEventRegressorSample(_ sample: MuseEventRegressorSample) {
        eventRegressorSamples.append(sample)
        trimRealtimeBuffer(&eventRegressorSamples)
    }

    private func appendGLMSample(_ sample: MuseGLMSample) {
        glmSamples.append(sample)
        trimRealtimeBuffer(&glmSamples)
    }

    private func appendAccelSample(_ sample: MuseAccelRealtimeSample) {
        accelRealtimeSamples.append(sample)
        trimRealtimeBuffer(&accelRealtimeSamples)
    }

    /// Drops samples older than `realtimeBufferMaxSeconds` (relative to the newest sample) so
    /// the live-preview buffers don't grow unbounded over a long task.
    private func trimRealtimeBuffer<T: MuseRealtimeTimestamped>(_ buffer: inout [T]) {
        guard let newest = buffer.last?.time else { return }
        let cutoff = newest - realtimeBufferMaxSeconds
        if let firstKept = buffer.firstIndex(where: { $0.time >= cutoff }), firstKept > 0 {
            buffer.removeFirst(firstKept)
        }
    }

    /// Updates `batteryPercent` from any battery packets in `batches`. Runs unconditionally
    /// whenever data streams (signal check, recording, or otherwise) -- not gated by
    /// `isRecording` or any feature flag.
    private func updateBatteryPercent(from batches: [MuseDecodedBatch]) {
        for batch in batches where batch.sensorType == .battery {
            guard let lastSample = batch.samples.last, let value = lastSample.values.first else { continue }
            let percent = Double(value)
            guard percent.isFinite, (0...100).contains(percent) else {
                NSLog("Muse streamed battery percentage is outside 0-100: %f", percent)
                continue
            }
            streamedBatteryPercent = percent
            batteryPercent = standardBatteryPercent ?? controlBatteryPercent ?? percent
            #if DEBUG
            if let controlBatteryPercent, abs(controlBatteryPercent - percent) > 5 {
                NSLog("Muse battery source difference: control %.2f%%; stream %.2f%%", controlBatteryPercent, percent)
            }
            #endif
        }
    }

    // MARK: Device command sequence
    // Mirrors OpenMuse.muse.MuseS.initialize_device / connect_and_initialize.

    private func sendInitializationSequence(preset: String) {
        guard connectedPeripheral != nil else { return }

        if let control = controlCharacteristic {
            connectedPeripheral?.setNotifyValue(true, for: control)
        }
        for characteristic in dataCharacteristics.values {
            connectedPeripheral?.setNotifyValue(true, for: characteristic)
        }

        Task { [weak self] in
            guard let self else { return }
            self.sendCommand("v6")
            try? await Task.sleep(nanoseconds: 200_000_000)
            self.sendCommand("s")
            try? await Task.sleep(nanoseconds: 200_000_000)
            self.sendCommand("h")
            try? await Task.sleep(nanoseconds: 200_000_000)
            self.sendCommand(preset)
            try? await Task.sleep(nanoseconds: 200_000_000)
            self.sendCommand("s")
            try? await Task.sleep(nanoseconds: 200_000_000)
            self.sendCommand("dc001")
            try? await Task.sleep(nanoseconds: 50_000_000)
            self.sendCommand("dc001")
            try? await Task.sleep(nanoseconds: 100_000_000)
            self.sendCommand("L1")
            try? await Task.sleep(nanoseconds: 300_000_000)
            self.sendCommand("s")
        }
    }

    private func sendHalt() {
        sendCommand("h")
    }

    private func sendCommand(_ token: String) {
        guard let peripheral = connectedPeripheral,
              let control = controlCharacteristic,
              let data = MuseBLE.encodeCommand(token)
        else { return }
        peripheral.writeValue(data, for: control, type: .withoutResponse)
    }

    // MARK: File helpers

    /// Documents/MuseData — visible via the Files app and iTunes/Finder file sharing
    /// once `UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace` are set (see project settings).
    public static func recordingsDirectory() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("MuseData", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

// MARK: - CBCentralManagerDelegate

extension MuseManager: CBCentralManagerDelegate {
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        beginRequestedScan()
    }

    public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name,
              name.lowercased().contains("muse")
        else { return }

        guard !seenPeripheralIDs.contains(peripheral.identifier) else { return }
        seenPeripheralIDs.insert(peripheral.identifier)
        discoveredDevices.append(MuseDevice(peripheral: peripheral, rssi: RSSI.intValue))
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connectionState = .connected
        connectedDeviceName = peripheral.name
            ?? discoveredDevices.first(where: { $0.id == peripheral.identifier })?.name
            ?? "MUSE headset"
        peripheral.discoverServices(nil)
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        connectionState = .failed(error?.localizedDescription ?? "Failed to connect to device.")
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard connectedPeripheral?.identifier == peripheral.identifier else { return }
        stopRecording()
        signalCheckTimer?.invalidate()
        signalCheckTimer = nil
        isCheckingSignal = false
        connectedPeripheral = nil
        controlCharacteristic = nil
        dataCharacteristics = [:]
        connectedDeviceName = nil
        batteryPercent = nil
        controlBatteryPercent = nil
        streamedBatteryPercent = nil
        standardBatteryPercent = nil
        connectionState = .idle
    }
}

// MARK: - CBPeripheralDelegate

extension MuseManager: CBPeripheralDelegate {
    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let services = peripheral.services else { return }
        for service in services {
            #if DEBUG
            print("Muse BLE service: \(service.uuid)")
            #endif
            peripheral.discoverCharacteristics(
                nil,
                for: service
            )
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil, let characteristics = service.characteristics else { return }
        for characteristic in characteristics {
            #if DEBUG
            print("Muse BLE characteristic: \(characteristic.uuid) in \(service.uuid)")
            #endif
            switch characteristic.uuid {
            case MuseBLE.batteryLevelUUID:
                if characteristic.properties.contains(.read) {
                    peripheral.readValue(for: characteristic)
                }
                if characteristic.properties.contains(.notify) || characteristic.properties.contains(.indicate) {
                    peripheral.setNotifyValue(true, for: characteristic)
                }
            case MuseBLE.controlUUID:
                controlCharacteristic = characteristic
                peripheral.setNotifyValue(true, for: characteristic)
            case MuseBLE.eegUUID, MuseBLE.otherUUID:
                dataCharacteristics[characteristic.uuid] = characteristic
            default:
                break
            }
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if characteristic.uuid == MuseBLE.controlUUID {
            if let error {
                NSLog("Muse control status read failed: %@", error.localizedDescription)
            } else if let value = characteristic.value,
                      let percent = controlBatteryDecoder.append(value) {
                controlBatteryPercent = percent
                batteryPercent = standardBatteryPercent ?? percent
                #if DEBUG
                print("Muse control battery: \(percent)%")
                #endif
            }
            return
        }
        if characteristic.uuid == MuseBLE.batteryLevelUUID {
            if let error {
                NSLog("Muse battery read failed: %@", error.localizedDescription)
            } else if let value = characteristic.value, let percent = MuseBLE.decodeBatteryLevel(value) {
                standardBatteryPercent = percent
                batteryPercent = percent
                #if DEBUG
                print("Muse standard BLE battery: \(percent)%")
                #endif
            } else {
                NSLog("Muse battery read returned an invalid Battery Level value.")
            }
            return
        }
        guard error == nil, let value = characteristic.value else { return }

        let isDataCharacteristic = characteristic.uuid == MuseBLE.eegUUID || characteristic.uuid == MuseBLE.otherUUID
        guard isDataCharacteristic else { return }

        signalCheckPacketCount += 1

        let batches = streamDecoder.decode(messageData: value, receivedAt: Date())
        guard !batches.isEmpty else { return }

        if isCheckingSignal {
            bufferOpticsForSignalCheck(batches)
            bufferEEGAndOrientationForSignalCheck(batches)
        }
        if isRecording {
            if isAcquisitionActive {
                let adjustedBatches = timeShifted(batches)
                recordingWriter?.write(batches: adjustedBatches)
                if isRealtimeProcessingEnabled {
                    realtimeProcessor.ingest(adjustedBatches)
                }
            }
            // else: StartMUSE hasn't fired yet for this recording -- discard this data (it was
            // still decoded above so signal-check buffering elsewhere is unaffected).
        }
        updateBatteryPercent(from: batches)
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        if let error {
            NSLog("Muse notification setup failed for %@: %@", characteristic.uuid.uuidString, error.localizedDescription)
            return
        }
        if characteristic.uuid == MuseBLE.controlUUID, characteristic.isNotifying {
            sendCommand("s")
        }
    }

    /// Subtracts `acquisitionTimeOffset` from every sample's `time` in `batches`. The offset is
    /// captured (as the earliest sample time across all sensor types in `batches`) the first time
    /// this runs after `beginMuseAcquisition()` flips the gate open, so the first retained sample
    /// reads `time=0` in the saved data files (and the real-time pipeline).
    private func timeShifted(_ batches: [MuseDecodedBatch]) -> [MuseDecodedBatch] {
        if acquisitionTimeOffset == nil {
            acquisitionTimeOffset = batches.compactMap { $0.samples.first?.time }.min() ?? 0
        }
        let offset = acquisitionTimeOffset ?? 0
        guard offset != 0 else { return batches }
        return batches.map { batch in
            MuseDecodedBatch(
                sensorType: batch.sensorType,
                channelLabels: batch.channelLabels,
                samples: batch.samples.map { MuseTimestampedSample(time: $0.time - offset, values: $0.values) }
            )
        }
    }

    /// Appends any optics samples in `batches` to `signalCheckOpticsTimes`/`Columns`, for
    /// `MuseFNIRSQualityEstimator.evaluate` to consume once the signal check window ends.
    private func bufferOpticsForSignalCheck(_ batches: [MuseDecodedBatch]) {
        for batch in batches where batch.sensorType == .optics {
            for sample in batch.samples {
                signalCheckOpticsTimes.append(sample.time)
                for (label, value) in zip(batch.channelLabels, sample.values) {
                    signalCheckOpticsColumns[label, default: []].append(value)
                }
            }
        }
    }

    /// Appends any EEG samples to `signalCheckEEGColumns` (for `MuseEEGQualityEstimator`) and
    /// any `ACC_Z` samples to `signalCheckAccZ` (for `MuseOrientationEstimator`), for both
    /// estimators to consume once the signal check window ends.
    private func bufferEEGAndOrientationForSignalCheck(_ batches: [MuseDecodedBatch]) {
        for batch in batches {
            switch batch.sensorType {
            case .eeg:
                for sample in batch.samples {
                    for (label, value) in zip(batch.channelLabels, sample.values) {
                        signalCheckEEGColumns[label, default: []].append(value)
                    }
                }
            case .accGyro:
                guard let accZIndex = batch.channelLabels.firstIndex(of: "ACC_Z") else { continue }
                for sample in batch.samples where accZIndex < sample.values.count {
                    signalCheckAccZ.append(sample.values[accZIndex])
                }
            default:
                break
            }
        }
    }
}
