import SwiftUI
import MuseKit
import MendiSereniBrainKit

struct DeviceSelectionScreen: View {
    let profile: ParticipantProfile
    let onContinue: (CaptureDevice) -> Void
    let onCognitiveTasksWithoutDevice: (ParticipantProfile) -> Void

    @ObservedObject private var mendi = MendiManager.shared
    @ObservedObject private var eeg = EEGManager.shared
    @ObservedObject private var muse = DeviceRuntime.muse
    @State private var selectedDevice: CaptureDevice?

    private var effectiveSelectedDevice: CaptureDevice? {
        selectedDevice ?? (availableDevices.count == 1 ? availableDevices.first : nil)
    }

    private var canContinue: Bool {
        guard let device = effectiveSelectedDevice, availableDevices.contains(device) else { return false }
        if device.usesMuseKit {
            return muse.connectedDeviceName != nil
        }
        return (!device.includesFNIRS || mendi.isConnected) &&
            (!device.includesEEG || eeg.isConnected)
    }

    private var availableDevices: [CaptureDevice] {
        let hasMendi = mendi.isDeviceInRange || mendi.isConnected
        let hasSereniBrain = eeg.isDeviceInRange || eeg.isConnected
        var devices = mendiDeviceOptions(
            mendiDetected: hasMendi,
            sereniBrainDetected: hasSereniBrain
        )
        if !muse.discoveredDevices.isEmpty || muse.connectedDeviceName != nil {
            // MuseKit's supported backend is Athena; legacy single-modality cases remain
            // decodable for existing recordings but are not new connection choices.
            devices.append(.museFNIRSEEG)
        }
        return devices
    }

    private var bluetoothIsOff: Bool {
        !mendi.isBluetoothOn && !eeg.isBluetoothOn &&
            muse.connectionState.failedMessage?.localizedCaseInsensitiveContains("bluetooth") == true
    }

    var body: some View {
        ZStack {
            AppPalette.background.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("Choose a device")
                        .font(.largeTitle.bold())
                    ProfileNameLabel(name: profile.name, profileID: profile.id, prefix: "Profile: ")
                        .foregroundStyle(.secondary)

                    ForEach(availableDevices) { device in
                        Button {
                            selectedDevice = device
                        } label: {
                            HStack(spacing: 14) {
                                Image(systemName: device.usesMuseKit ? "brain.head.profile" : "waveform.path.ecg")
                                    .font(.title2)
                                    .foregroundStyle(AppPalette.cyan)
                                    .frame(width: 38)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(device.title).font(.headline)
                                    Text(device.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    DeviceBatteryStatusView(device: device)
                                }
                                Spacer()
                                if effectiveSelectedDevice == device {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(AppPalette.green)
                                }
                            }
                            .padding()
                            .background(AppPalette.card)
                            .overlay(
                                RoundedRectangle(cornerRadius: 16)
                                    .stroke(effectiveSelectedDevice == device ? AppPalette.cyan : .clear, lineWidth: 2)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 16))
                        }
                        .buttonStyle(.plain)
                    }

                    connectionPanel

                    Button {
                        guard let device = effectiveSelectedDevice else { return }
                        onContinue(device)
                    } label: {
                        Text("Start Session")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding()
                    }
                    .buttonStyle(PrimaryActionStyle())
                    .disabled(!canContinue)

                    if availableDevices.isEmpty {
                        VStack(spacing: 12) {
                            Label(
                                bluetoothIsOff
                                    ? "Bluetooth is off"
                                    : "No compatible devices found",
                                systemImage: bluetoothIsOff ? "bolt.slash.fill" : "antenna.radiowaves.left.and.right.slash"
                            )
                            .font(.headline)
                            .foregroundStyle(AppPalette.warning)
                            .frame(maxWidth: .infinity)

                            Text(
                                bluetoothIsOff
                                    ? "Turn on Bluetooth in Settings, then rescan."
                                    : "Make sure your device is powered on, nearby, and broadcasting."
                            )
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)

                            Button(action: rescanDevices) {
                                Label("Rescan for devices", systemImage: "arrow.clockwise")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity)
                                    .padding()
                            }
                            .buttonStyle(PrimaryActionStyle())

                            Button {
                                onCognitiveTasksWithoutDevice(profile)
                            } label: {
                                Label("Cognitive Tasks (without device)", systemImage: "brain.head.profile")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity)
                                    .padding()
                            }
                            .buttonStyle(SecondaryActionStyle())
                        }
                        .padding()
                        .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 18))
                    }

                    if !canContinue {
                        Text(connectionHelp)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                    }
                }
                .padding()
                .frame(maxWidth: 620)
                .frame(maxWidth: .infinity)
            }
        }
        .navigationTitle("Device")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            muse.startScanning()
        }
        .onChange(of: availableDevices) { _, devices in
            if let selectedDevice, !devices.contains(selectedDevice) {
                self.selectedDevice = nil
            }
        }
        .onDisappear {
            muse.stopScanning()
        }
    }

    @ViewBuilder
    private var connectionPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Connection status")
                .font(.headline)
            if effectiveSelectedDevice?.usesMuseKit == true {
                statusRow(
                    title: "MUSE headset",
                    status: muse.connectionState.description,
                    connected: muse.connectedDeviceName != nil
                )
                if muse.connectedDeviceName == nil {
                    if muse.discoveredDevices.isEmpty {
                        Text("Searching for MUSE headsets…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(muse.discoveredDevices) { device in
                            Button {
                                muse.connect(to: device)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading) {
                                        Text(device.name)
                                        Text("Signal: \(device.rssi) dBm")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text("Connect")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(AppPalette.cyan)
                                }
                                .padding(.vertical, 5)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                if let connectedName = muse.connectedDeviceName {
                    Text("Connected to \(connectedName)")
                        .font(.caption)
                        .foregroundStyle(AppPalette.green)
                }
            } else {
                if mendi.isDeviceInRange || mendi.isConnected {
                    statusRow(
                        title: "fNIRS device",
                        status: mendi.connectionStatus,
                        connected: mendi.isConnected
                    )
                }
                if eeg.isDeviceInRange || eeg.isConnected {
                    statusRow(
                        title: "EEG device",
                        status: eeg.connectionStatus,
                        connected: eeg.isConnected
                    )
                }
            }
            if !availableDevices.isEmpty {
                Button(action: rescanDevices) {
                    Label("Rescan for devices", systemImage: "arrow.clockwise")
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppPalette.cyan)
                .frame(maxWidth: .infinity)
            }
        }
        .padding()
        .background(AppPalette.card)
        .clipShape(RoundedRectangle(cornerRadius: 18))
    }

    private var connectionHelp: String {
        if bluetoothIsOff {
            return "Turn on Bluetooth in Settings to find nearby devices."
        }
        guard let selectedDevice = effectiveSelectedDevice else { return "Choose a device to continue." }
        if selectedDevice.usesMuseKit {
            return "Power on your MUSE headset and connect to it above."
        }
        if selectedDevice.includesFNIRS && selectedDevice.includesEEG {
            return "Power on both the fNIRS and EEG devices. Both must be connected."
        }
        return selectedDevice.includesFNIRS
            ? "Power on the fNIRS device and keep it nearby."
            : "Power on the EEG device and keep it nearby."
    }

    private func rescanDevices() {
        selectedDevice = nil
        mendi.rescan()
        eeg.reconnect()
        muse.startScanning()
    }

    private func statusRow(title: String, status: String, connected: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: connected ? "checkmark.circle.fill" : "antenna.radiowaves.left.and.right")
                .foregroundStyle(connected ? AppPalette.green : AppPalette.warning)
            Text(title).fontWeight(.medium)
            Spacer()
            Text(status).font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

private extension MuseConnectionState {
    var failedMessage: String? {
        guard case .failed(let message) = self else { return nil }
        return message
    }
}

struct SignalQualityScreen: View {
    let profile: ParticipantProfile
    let device: CaptureDevice
    let onContinue: (Bool, String) -> Void

    @StateObject private var checker = SignalCheckController()

    private var canStartCheck: Bool {
        if device.usesMuseKit { return DeviceRuntime.muse.connectedDeviceName != nil }
        return (!device.includesFNIRS || MendiManager.shared.isConnected) &&
            (!device.includesEEG || EEGManager.shared.isConnected)
    }

    var body: some View {
        ZStack {
            AppPalette.background.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 20) {
                    Text("Check \(device.subtitle) data quality")
                        .font(.largeTitle.bold())
                    Text("Wear the selected device comfortably and keep still while we check the sensor contact.")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                    DeviceBatteryStatusView(device: device)

                    SignalHeadGraphic(device: device, result: checker.result, isChecking: checker.isChecking)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)

                    if checker.isChecking {
                        VStack(spacing: 10) {
                            ProgressView(value: Double(10 - checker.secondsRemaining), total: 10)
                                .tint(AppPalette.cyan)
                            Text("Checking signal… \(checker.secondsRemaining) seconds remaining")
                                .foregroundStyle(.secondary)
                                .font(.subheadline)
                        }
                        .padding()
                        .frame(maxWidth: .infinity)
                        .background(AppPalette.card)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                    } else if let result = checker.result {
                        qualityResult(result)
                    } else {
                        Text("This check takes 10 seconds. We’ll check the selected \(device.subtitle) signal before your session.")
                            .font(.subheadline)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                    }

                    if let connectionError = checker.connectionError {
                        Label(connectionError, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(AppPalette.warning)
                            .multilineTextAlignment(.center)
                    }

                    if checker.isChecking {
                        Button("Cancel check") { checker.cancel() }
                            .foregroundStyle(.secondary)
                    } else if checker.result == nil {
                        Button {
                            checker.start(device: device)
                        } label: {
                            Label("Start 10-second check", systemImage: "waveform.path.ecg")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding()
                        }
                        .buttonStyle(PrimaryActionStyle())
                        .disabled(!canStartCheck)
                    }
                }
                .padding()
                .frame(maxWidth: 620)
                .frame(maxWidth: .infinity)
            }
        }
        .navigationTitle("Signal quality")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { checker.cancel() }
    }

    @ViewBuilder
    private func qualityResult(_ result: SignalCheckResult) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(
                result.passed ? "Quality check passed" : "Quality needs attention",
                systemImage: result.passed ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
            )
            .font(.headline)
            .foregroundStyle(result.passed ? AppPalette.green : AppPalette.warning)

            Text(result.summary)
                .font(.subheadline)
                .foregroundStyle(.secondary)

            ForEach(Array(result.channels.enumerated()), id: \.offset) { _, channel in
                HStack {
                    Text(channel.name)
                    Spacer()
                    Text(channel.result)
                        .foregroundStyle(channel.passed ? AppPalette.green : AppPalette.warning)
                }
                .font(.caption)
            }

            if result.passed {
                Button {
                    onContinue(true, "")
                } label: {
                    Text("Continue")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding()
                }
                .buttonStyle(PrimaryActionStyle())
            } else {
                VStack(spacing: 10) {
                    Label("Signal quality is below target.", systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppPalette.warning)
                        .multilineTextAlignment(.center)
                    Text("You may continue, but the recorded signal could be less reliable.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button {
                        onContinue(false, result.summary)
                    } label: {
                        Text("Continue with quality warning")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding()
                    }
                    .buttonStyle(PrimaryActionStyle())
                }
            }

            Button {
                checker.start(device: device)
            } label: {
                Text("Repeat 10-second check")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding()
            }
            .buttonStyle(SecondaryActionStyle())
        }
        .padding()
        .background(AppPalette.card)
        .clipShape(RoundedRectangle(cornerRadius: 18))
    }
}

struct DeviceBatteryStatusView: View {
    let device: CaptureDevice

    @ObservedObject private var mendi = MendiManager.shared
    @ObservedObject private var eeg = EEGManager.shared
    @ObservedObject private var muse = DeviceRuntime.muse

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if device.usesMuseKit {
                batteryRow(connected: muse.connectedDeviceName != nil, percent: muse.batteryPercent.map(Int.init))
            } else if device == .mendiSereniBrain {
                batteryRow(connected: eeg.isConnected, percent: eeg.batteryPercent)
            } else {
                if device.includesFNIRS {
                    batteryRow(connected: mendi.isConnected, percent: mendi.batteryPercent)
                }
                if device.includesEEG {
                    batteryRow(connected: eeg.isConnected, percent: eeg.batteryPercent)
                }
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func batteryRow(
        connected: Bool,
        percent: Int?,
    ) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "battery.100")
            Text("Device battery:")
            if !connected {
                Text("disconnected")
            } else if let percent {
                Text("\(min(max(percent, 0), 100))%")
            } else {
                Text("level unavailable")
            }
        }
    }
}

private struct SignalHeadGraphic: View {
    let device: CaptureDevice
    let result: SignalCheckResult?
    let isChecking: Bool

    var body: some View {
        ZStack {
            Image("HeadAvatar")
                .resizable()
                .scaledToFit()
                .frame(width: 260, height: 260)
            HStack(spacing: isCombinedMuse ? 8 : device.usesMuseKit ? 7 : 18) {
                ForEach(Array(sensorColors.enumerated()), id: \.offset) { offset, color in
                    VStack(spacing: 3) {
                        RoundedRectangle(cornerRadius: 5)
                            .fill(isChecking ? Color.gray : color)
                            .frame(width: device.usesMuseKit && !isCombinedMuse ? 20 : 30, height: 32)
                            .overlay(RoundedRectangle(cornerRadius: 5).stroke(.black.opacity(0.5)))
                        if isCombinedMuse {
                            Text(["L EEG", "L NIRS", "Front", "R NIRS", "R EEG"][offset])
                                .font(.system(size: 7, weight: .semibold))
                                .foregroundStyle(.black)
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.gray.opacity(0.85), in: RoundedRectangle(cornerRadius: 10))
            .offset(x: 8, y: -62)
        }
        .accessibilityLabel("Headband sensor contact illustration")
    }

    private var isCombinedMuse: Bool {
        device.usesMuseKit && device.includesFNIRS && device.includesEEG
    }

    private var sensorColors: [Color] {
        let expectedCount = isCombinedMuse ? 5 : device.usesMuseKit
            ? (device.includesFNIRS ? 4 : 0) + (device.includesEEG ? 4 : 0)
            : (device.includesFNIRS ? 3 : 0) + (device.includesEEG ? 1 : 0)
        guard let result else { return Array(repeating: Color.gray.opacity(0.7), count: expectedCount) }
        let fallback = result.passed ? AppPalette.green : AppPalette.warning
        let measured = result.channels.map { $0.passed ? AppPalette.green : AppPalette.warning }
        return (measured + Array(repeating: fallback, count: expectedCount)).prefix(expectedCount).map { $0 }
    }
}

private extension MuseConnectionState {
    var description: String {
        switch self {
        case .idle: "Idle"
        case .scanning: "Searching…"
        case .connecting: "Connecting…"
        case .connected: "Connected"
        case .checkingSignal(let seconds): "Checking (\(seconds)s)"
        case .ready: "Ready"
        case .failed(let message): message
        }
    }
}

struct SessionModeScreen: View {
    let profile: ParticipantProfile
    let sessionID: UUID
    let device: CaptureDevice
    let onQuickSession: () -> Void
    let onLiveBrainView: () -> Void
    let onFullCognitiveTraining: () -> Void

    var body: some View {
        ZStack {
            AppPalette.background.ignoresSafeArea()
            VStack(spacing: 22) {
                Text("What would you like to do today?")
                    .font(.largeTitle.bold())
                ProfileNameLabel(name: profile.name, profileID: profile.id, suffix: " · \(device.title)")
                    .foregroundStyle(.secondary)
                DeviceBatteryStatusView(device: device)
                Button(action: onQuickSession) {
                    VStack(alignment: .leading, spacing: 9) {
                        Label("Quick 2-minute session", systemImage: "timer")
                            .font(.title3.bold())
                        Text("Record two minutes of \(device.subtitle) data.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                }
                .buttonStyle(PrimaryActionStyle())

                Button(action: onLiveBrainView) {
                    VStack(alignment: .leading, spacing: 9) {
                        Label("Live Brain View", systemImage: "waveform.path.ecg.rectangle")
                            .font(.title3.bold())
                        Text("Watch your brain activity update in real time.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                }
                .buttonStyle(PrimaryActionStyle())

                Button(action: onFullCognitiveTraining) {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Full Cognitive Training Session", systemImage: "puzzlepiece.extension")
                            .font(.title3.bold())
                        Text("Choose from memory, N-back, and reaction-time tasks.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                }
                .buttonStyle(PrimaryActionStyle())

                Spacer()
            }
            .padding()
            .frame(maxWidth: 620)
        }
        .navigationTitle("Start session")
        .navigationBarTitleDisplayMode(.inline)
    }
}
