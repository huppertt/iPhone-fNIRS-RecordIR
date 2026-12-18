//
//  MendiBLE.swift
//  NIRS_EEG
//
//  Created by Theodore Huppert on 8/4/26.
//

import Foundation
import CoreBluetooth
import Combine

public final class MendiManager: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    
    // Shared instance so the device-connect screen and the data acquisition view control the
    // same BLE session instead of each creating (and re-scanning with) their own manager.
    public static let shared = MendiManager()
    
    private var centralManager: CBCentralManager!
    private var peripheral: CBPeripheral?
    
    @Published public var MarkEvent = false
    @Published public var isBluetoothOn = false
    @Published public var connectionStatus = "Disconnected"
    @Published public private(set) var batteryPercent: Int?
    @Published public private(set) var batteryStatus: MendiBatteryStatus?
    @Published public private(set) var isDeviceInRange = false
    @Published public var data =
           Array(repeating: [Double](), count: 15)
    @Published public var isConnected = false
    @Published public var deviceInfo = "Not connected"
    /// Wavelength intensities *before* ambient subtraction, same column order as `data[0...5]`
    /// ([Left660, Left805, Right660, Right805, SS660, SS805]). Ambient correction removes the
    /// mains flicker that `NIRSQualityEstimator.ambientLight` looks for (measured 0.0121 ->
    /// 0.0011 on the lights-flashing capture), so the room-light warning has to be computed
    /// from these uncorrected series while SCI and MBLL use the corrected `data`.
    @Published public var rawUncorrected =
           Array(repeating: [Double](), count: 6)
    /// The three LED-off ambient references, one per optode, in row order
    /// [Left, Right, Short-separation]. Appended in lockstep with `data` and `rawUncorrected`
    /// so all three arrays stay index-aligned. Saved to the raw CSV alongside the
    /// uncorrected wavelengths so a recording can be re-derived offline: the corrected
    /// intensity is `max(raw - ambient, minIntensity)`.
    @Published public var ambient =
           Array(repeating: [Double](), count: 3)
    @Published public var collecting = false
    @Published public var data_cnt = 0
    
    private var LPF_baseline0:Double = 0.0
    private var LPF_baseline1:Double = 0.0
    private var LPF_baseline2:Double = 0.0
    private var LPF_baseline3:Double = 0.0
    private var LPF_baseline4:Double = 0.0
    private var LPF_baseline5:Double = 0.0
    private var baseline_cnt = 0

    /// Floor applied after ambient subtraction so that `log(I/I0)` stays finite when room
    /// light exceeds the LED return (see `decodePacket`). One count is well below the
    /// device's noise floor (the dimmest real channel sits at ~9000 counts), so this only
    /// engages on genuinely saturated/buried samples.
    private let minIntensity: Double = 1.0
    
    /// Fixed MBLL baseline (mean raw two-wavelength intensities), established once from a
    /// "Check Data Quality" run (see `DeviceQualityCheckController` in DeviceConnectView.swift)
    /// and then reused for every Start/Stop recording for the rest of the session, so HbO2/HbR
    /// magnitudes stay comparable across scans instead of each scan re-normalizing to its own
    /// first ~20 samples. Order matches `LPF_baseline0...5`: [Right660, Right805, Left660,
    /// Left805, SS660, SS805]. `nil` until a check has completed, in which case `decodePacket`
    /// falls back to the legacy running-average baseline below.
    private var sessionBaseline: [Double]?
    /// Whether `sessionBaseline` is set -- exposed for the UI to confirm a baseline has been
    /// captured for this session.
    @Published public private(set) var hasSessionBaseline = false
    
    private var dataCharacteristic: CBCharacteristic?
    private var commandCharacteristic: CBCharacteristic?
    
    
    // UUIDs from Python
    let dataUUID = CBUUID(string: "FC3EABB1-C6C4-49E6-922A-6E551C455AF5")
    let commandUUID = CBUUID(string: "FC3EABB2-C6C4-49E6-922A-6E551C455AF5")
    private let batteryLevelUUID = CBUUID(string: "2A19")
    private let batteryADCUUID = CBUUID(string: "FC3EABB4-C6C4-49E6-922A-6E551C455AF5")
    private var hasStandardBatteryReading = false

    let startCommand = Data([
        0x10,0x1e,0x1d,0x00,0x01,0x00,0x00
    ])

    let stopCommand = Data([
       0x10,0x1e,0x1d,0x00,0x00,0x00,0x00
    ])

    public func startCollection() {

            guard let peripheral,
                  let cmd = commandCharacteristic,
                  let dataChar = dataCharacteristic else {
                return
            }

            self.data =
              Array(repeating: [Double](), count: 15)
            self.rawUncorrected =
              Array(repeating: [Double](), count: 6)
            self.ambient =
              Array(repeating: [Double](), count: 3)
        
            self.data_cnt = -1
            collecting = true

            peripheral.setNotifyValue(true,
                                      for: dataChar)

            peripheral.writeValue(startCommand,
                                  for: cmd,
                                  type: .withResponse)
            
        }

    public func stopCollection() {

            collecting = false

            guard let peripheral,
                  let cmd = commandCharacteristic,
                  let dataChar = dataCharacteristic else {
                return
            }

            peripheral.setNotifyValue(false,
                                      for: dataChar)

            peripheral.writeValue(stopCommand,
                                  for: cmd,
                                  type: .withResponse)
        }
    
    override init() {
        super.init()
        // 1. Initialize the Central Manager
        self.centralManager = CBCentralManager(delegate: self, queue: nil)
    }
    
    // 2. REQUIRED: Check the Bluetooth hardware state
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            isBluetoothOn = true
            connectionStatus = "Scanning..."
            // 3. Start scanning for peripherals
            // Pass specific CBUUIDs instead of nil to scan for targeted hardware
            centralManager.scanForPeripherals(withServices: nil, options: nil)
        } else {
            isBluetoothOn = false
            isDeviceInRange = false
            connectionStatus = "Bluetooth Unavailable"
        }
    }
    
    // 4. Handle discovered peripherals
    public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String : Any], rssi RSSI: NSNumber) {
        print("Discovered: \(peripheral.name ?? "Unknown Device")")
        
        // Example logic: Connect to a specific device by matching its name
        if let deviceName = peripheral.name, deviceName == "Mendi" {
            isDeviceInRange = true
            // Keep a strong reference to the peripheral, otherwise it gets deallocated
            self.peripheral = peripheral
            self.peripheral?.delegate = self
            
            // Stop scanning to preserve battery life
            centralManager.stopScan()
            
            // 5. Connect to the peripheral
            centralManager.connect(peripheral, options: nil)
            connectionStatus = "Connecting..."
        }
    }
    
    // 6. Handle successful connection
    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        batteryPercent = nil
        batteryStatus = nil
        hasStandardBatteryReading = false
        connectionStatus = "Connected"
        print("Successfully connected!")
        deviceInfo = "fNIRS connected"
        isConnected = true
        // 7. Optional: Discover services offered by the peripheral
        peripheral.discoverServices(nil)
    }
    
    // 8. Handle connection failures
    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        connectionStatus = "Connection Failed"
        print("Failed to connect: \(String(describing: error?.localizedDescription))")
    }
    
    // 9. Handle disconnections
    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        connectionStatus = "Disconnected"
        self.peripheral = nil
        isDeviceInRange = false
        self.dataCharacteristic = nil
        self.commandCharacteristic = nil
        batteryPercent = nil
        batteryStatus = nil
        hasStandardBatteryReading = false
        isConnected = false
        deviceInfo = "Not connected"
        // A dropped link means the next connection starts from scratch: the headset may have
        // been re-seated and the device power-cycled, so the previous check no longer
        // describes the signal we would record.
        print("Disconnected from peripheral")
    }
    
    /// Establishes (or replaces) the session-wide MBLL baseline from raw two-wavelength
    /// intensities collected during a "Check Data Quality" run. Parameter order matches
    /// `self.data[0...5]`: left/right long channels plus the shared short-separation channel.
    public func setSessionBaseline(left660: Double, left805: Double, right660: Double, right805: Double, ss660: Double, ss805: Double) {
        sessionBaseline = [right660, right805, left660, left805, ss660, ss805]
        hasSessionBaseline = true
    }
    
    /// Clears any established session baseline -- called on `reconnect()` (a power-cycled
    /// device's optode intensities won't match the old baseline) so `decodePacket` falls back
    /// to its legacy running-average baseline until a fresh "Check Data Quality" run
    /// re-establishes one.
    public func clearSessionBaseline() {
        sessionBaseline = nil
        hasSessionBaseline = false
        // The quality check and the baseline come from the same 20s window, so they expire
        // together: a power-cycled or re-seated headset invalidates both.
        LPF_baseline0 = 0.0
        LPF_baseline1 = 0.0
        LPF_baseline2 = 0.0
        LPF_baseline3 = 0.0
        LPF_baseline4 = 0.0
        LPF_baseline5 = 0.0
        baseline_cnt = 0
    }
    
    /// Forgets any current/pending peripheral and restarts scanning. The fNIRS and EEG boards
    /// share a single power switch, so a full reconnect always requires physically power-
    /// cycling both devices; this just puts the BLE session back into a scanning state so the
    /// app picks the fNIRS device back up once it reboots.
    public func reconnect() {
        if let peripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }
        self.peripheral = nil
        isDeviceInRange = false
        self.dataCharacteristic = nil
        self.commandCharacteristic = nil
        self.batteryPercent = nil
        batteryStatus = nil
        hasStandardBatteryReading = false
        isConnected = false
        deviceInfo = "Not connected"
        clearSessionBaseline()
        
        if centralManager.state == .poweredOn {
            connectionStatus = "Scanning..."
            centralManager.scanForPeripherals(withServices: nil, options: nil)
        }
    }

    public func rescan() {
        guard centralManager.state == .poweredOn else {
            connectionStatus = "Bluetooth Unavailable"
            return
        }
        if let peripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }
        self.peripheral = nil
        isDeviceInRange = false
        dataCharacteristic = nil
        commandCharacteristic = nil
        batteryPercent = nil
        batteryStatus = nil
        hasStandardBatteryReading = false
        isConnected = false
        deviceInfo = "Not connected"
        connectionStatus = "Scanning..."
        centralManager.stopScan()
        centralManager.scanForPeripherals(withServices: nil, options: nil)
    }
    
    // 10. Handle service discovery (CBPeripheralDelegate)
    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            print("Mendi service discovery failed: \(error.localizedDescription)")
            return
        }
        guard let services = peripheral.services else { return }
        for service in services {
            print("Discovered service: \(service.uuid)")
            // Optional: Discover characteristics for the service
            peripheral.discoverCharacteristics(nil, for: service)
            
            
        }
        
    }
    public func peripheral(_ peripheral: CBPeripheral,
                        didDiscoverCharacteristicsFor service: CBService,
                        error: Error?) {

            if let error {
                print("Mendi characteristic discovery failed: \(error.localizedDescription)")
                return
            }
            guard let chars = service.characteristics else { return }

            for c in chars {

                if c.uuid == dataUUID {
                    dataCharacteristic = c
                }

                if c.uuid == commandUUID {
                    commandCharacteristic = c
                }

                if c.uuid == batteryLevelUUID || c.uuid == batteryADCUUID {
                    if c.properties.contains(.read) {
                        peripheral.readValue(for: c)
                    }
                    if c.properties.contains(.notify) || c.properties.contains(.indicate) {
                        peripheral.setNotifyValue(true, for: c)
                    }
                }
            }
        }
    public func peripheral(_ peripheral: CBPeripheral,
                        didUpdateValueFor characteristic: CBCharacteristic,
                        error: Error?) {

            if characteristic.uuid == batteryLevelUUID || characteristic.uuid == batteryADCUUID {
                if let error {
                    print("Mendi battery read failed: \(error.localizedDescription)")
                    return
                }
                guard let packet = characteristic.value else {
                    print("Mendi battery read returned no data")
                    return
                }
                if characteristic.uuid == batteryLevelUUID {
                    guard packet.count == 1, let byte = packet.first, byte <= 100 else {
                        print("Mendi standard battery level is invalid")
                        return
                    }
                    hasStandardBatteryReading = true
                    batteryPercent = Int(byte)
                } else {
                    do {
                        let status = try MendiBatteryStatus(decoding: packet)
                        batteryStatus = status
                        if !hasStandardBatteryReading { batteryPercent = status.percent }
                    } catch {
                        print("Mendi battery ADC packet is invalid: \(error)")
                    }
                }
                return
            }

            guard characteristic.uuid == dataUUID,
                  let packet = characteristic.value else {
                return
            }

            decodePacket(packet)
        }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error, characteristic.uuid == batteryLevelUUID || characteristic.uuid == batteryADCUUID {
            print("Mendi battery notification subscription failed: \(error.localizedDescription)")
        }
    }
    func decodePacket(_ packet: Data) {

        // Replace this with your protobuf decoder
        var decoded: [UInt32: ProtoValue] = [:]
        do{
            decoded = try decodeNested(packet)
            //print(decoded)
            
        }catch{
            print("error")
        }
        
        var values = [Double](repeating: 0.0, count: 16)
        // print(decoded)
        for key in 1...16 {
            if case .float(let value) = decoded[UInt32(key)] {
                values[key - 1] = Double(value)
            } else if case .int(let value) = decoded[UInt32(key)] {
                // The Mendi encodes these as protobuf int32/int64, so negative readings arrive
                // as large two's-complement varints near 2^64. Without reinterpreting the bit
                // pattern, a negative sample becomes ~1.8e19 and destroys the MBLL.
                // Confirmed on-device: fields 8-10 go negative when ambient exceeds the
                // returned signal (e.g. the headset off-head under bright room light).
                values[key - 1] = Double(Int64(bitPattern: value))
            }
        }
        //print(values)
        
        DispatchQueue.main.async {
            /*
             1: NIRS_EEG.ProtoValue.int(18446744073709551210)
             2: NIRS_EEG.ProtoValue.int(16205)
             3: NIRS_EEG.ProtoValue.int(280)
             4: NIRS_EEG.ProtoValue.int(527)
             5: NIRS_EEG.ProtoValue.int(18446744073709550748)
             6: NIRS_EEG.ProtoValue.int(18446744073709551192)
             7: NIRS_EEG.ProtoValue.float(20.3125)
             
             8: NIRS_EEG.ProtoValue.int(434508)  - NIRS DATA 660nm, channel 1
             9: NIRS_EEG.ProtoValue.int(425525) - NIRS DATA 660nm, channel 2
             10: NIRS_EEG.ProtoValue.int(245806) - NIRS DATA 660nm, channel 3 (short separation)
             11: NIRS_EEG.ProtoValue.int(1141284) - NIRS DATA 805nm, channel 1
             12: NIRS_EEG.ProtoValue.int(1092127) - NIRS DATA 805nm, channel 2
             13: NIRS_EEG.ProtoValue.int(858085) - NIRS DATA 805nm, channel 3 (short separation)
             
             14: NIRS_EEG.ProtoValue.int(229959)  - These are clearly also NIRS, but processed data somehow
             15: NIRS_EEG.ProtoValue.int(248447)  - These are clearly also NIRS, but processed data somehow
             16: NIRS_EEG.ProtoValue.int(121288)
             */
            
            // FIELD LAYOUT: three DETECTOR TRIPLETS, not two wavelength banks.
            //
            //      fields  8, 9,10  -> LEFT optode   (805nm, 660nm, ambient)
            //      fields 11,12,13  -> RIGHT optode  (805nm, 660nm, ambient)
            //      fields 14,15,16  -> SHORT-SEP     (805nm, 660nm, ambient)
            //
            // CONFIRMED by a direct causal test (mendi_cover_test_raw.npy, 270s, off-head).
            // The user covered and released one optode at a time while recording:
            //
            //      30-60s   cover RIGHT   -> f11,f12 modulate 19.1x / 18.4x over rest
            //      90-120s  cover LEFT    -> f8, f9  modulate 10.4x /  9.7x
            //      150-180s cover MIDDLE  -> f14,f15 modulate 19.5x / 17.5x
            //
            // Each thumb moved exactly ONE triplet and left the other two alone; within a
            // covered triplet the members correlate at r = 0.96...1.00. Blocking one optode
            // must kill BOTH of its wavelengths, so a triplet is one detector, not one
            // wavelength. This supersedes the previous wavelength-major reading, which was
            // inferred from ambient-offset correlations; that reasoning could not distinguish
            // "shared detector" from "shared wavelength", and a direct manipulation can.
            //
            // It also explains the reported symptom exactly: covering the RIGHT optode
            // changed f11 and f12, which the old code labelled "805 Right" and "805 Left" --
            // i.e. one wavelength across two channels, which is what the user observed.
            //
            // THIRD ELEMENT IS AMBIENT, not a channel. On-head with the lights off, the two
            // real wavelengths of every optode peak at exactly the 1.19Hz heart rate, while
            // f10/f13/f16 peak at 0.70/1.58/1.07Hz (i.e. no cardiac lock) and have much lower
            // SNR. During the lights-flashing period f10/f13/f16 responded the MOST of all
            // nine fields (55x/71x/80x). The old mapping used f10/f13 as the short-separation
            // channel, so the app's "SS" was really two ambient traces -- which is why its
            // SCI was always poor.
            //
            // WHICH MEMBER IS 805 vs 660: the first member of each triplet is 805nm. Two
            // independent measures agree. (a) Pulsatile AC/DC is larger for member 1 in all
            // three optodes (1.87x, 1.43x, 1.42x); arterial blood absorbs roughly twice as
            // much at 805nm as at 660nm at normal SpO2, so the more strongly modulated
            // wavelength is 805. (b) Member 1 is brighter in DC, by 2.16x / 2.25x on the two
            // LONG channels but only 1.34x on the SHORT one. A fixed LED-power or detector-
            // responsivity difference would be constant across optodes; a difference that
            // shrinks with path length is tissue absorption, identifying member 2 as the
            // strongly absorbed 660nm (HbR extinction at 660nm is ~4x that at 805nm).
            //
            // LEFT vs RIGHT is now fixed by the physical test above rather than assumed.
            //
            // SIGNAL QUALITY: the short-separation pair is by far the cleanest (cardiac SNR
            // 42.2/41.3dB, DC ~529331/394877) because it is closest to the source -- the
            // opposite of the old code's assumption that it was the dimmest. The long
            // channels run 30.9/16.1dB (left) and 27.6/15.4dB (right).
            //
            // AMBIENT IS *NOT* PRE-SUBTRACTED BY THE DEVICE -- unlike the Muse, where the
            // firmware already removes it. The third element of each triplet is a raw
            // LED-off sample that must be subtracted here. Evidence, from the 210-240s
            // lights-flashing segment of the cover test:
            //
            //   * Room light appears in the wavelength fields at full amplitude. The
            //     lights-on/off step is nearly identical across all three members of a
            //     triplet (Left -193539/-212279/-244134, Right +403808/+384603/+365185,
            //     SS +252350/+249872/+241333), i.e. it adds to the wavelengths rather
            //     than having been removed.
            //   * corr(wavelength, ambient) during flashing is r = 0.9994-0.9999.
            //   * Regressing each high-passed wavelength on its own high-passed ambient
            //     gives a gain of k = 0.9995, 1.0002, 1.0028, 1.0013, 1.0008, 1.0009 --
            //     unity to within 0.3% -- explaining 99.95-99.99% of the variance. So
            //     plain 1:1 subtraction is the correct correction; no per-channel scaling
            //     is needed.
            //   * Subtracting removes 28-60x of the flashing artifact (SD 1126284 -> 20362
            //     on Left805, 254364 -> 4220 on SS805).
            //
            // Why this matters for MBLL: ambient is 21-51% of raw DC even with the room
            // lights OFF, and 60-86% on the long channels with them ON. Because MBLL takes
            // log(I/I0), an ambient level that differs between baseline and measurement
            // injects a spurious dOD directly. The observed ambient swing in a single
            // lights-on recording (112476 counts on Left) corresponds to an artifact of up
            // to 0.73 dOD -- far larger than any real hemodynamic response.
            //
            // CLAMP: under bright room light the 660nm LED signal is genuinely smaller than
            // the ambient level on the long channels, so the difference can go <= 0 (25% of
            // samples on Left660 in the lights-on capture). That is a real "signal is buried"
            // condition, not a decoding error. We floor at `minIntensity` to keep log()
            // finite; the ambient-light quality warning is what should reject such data.
            func deambient(_ raw: Double, _ ambient: Double) -> Double {
                return max(raw - ambient, self.minIntensity)
            }

            let ambientLeft = values[9]
            let ambientRight = values[12]
            let ambientSS = values[15]

            let raw805Left = deambient(values[7], ambientLeft)
            let raw660Left = deambient(values[8], ambientLeft)

            let raw805Right = deambient(values[10], ambientRight)
            let raw660Right = deambient(values[11], ambientRight)

            let raw805SS = deambient(values[13], ambientSS)
            let raw660SS = deambient(values[14], ambientSS)
            
            // Order: [Right660, Right805, Left660, Left805, SS660, SS805] -- matches
            // `sessionBaseline`/`setSessionBaseline(...)`.
            let baseline: [Double]
            if let sessionBaseline = self.sessionBaseline {
                // A "Check Data Quality" run already established a fixed baseline for this
                // session (see DeviceConnectView.swift's DeviceQualityCheckController) -- reuse
                // it for every Start/Stop recording so HbO2/HbR magnitudes stay comparable
                // across scans, rather than each recording re-normalizing to its own first
                // ~20 samples.
                baseline = sessionBaseline
            } else {
                // Legacy fallback (no "Check Data Quality" run has completed yet this
                // connection): accumulate a running-mean baseline from this connection's first
                // ~20 samples, same as the original behavior.
                self.LPF_baseline0 = self.LPF_baseline0 + raw660Right
                self.LPF_baseline1 = self.LPF_baseline1 + raw805Right
                self.LPF_baseline2 = self.LPF_baseline2 + raw660Left
                self.LPF_baseline3 = self.LPF_baseline3 + raw805Left
                self.LPF_baseline4 = self.LPF_baseline4 + raw660SS
                self.LPF_baseline5 = self.LPF_baseline5 + raw805SS
                self.baseline_cnt = self.baseline_cnt + 1
                
                guard self.baseline_cnt > 20 else { return }
                baseline = [
                    self.LPF_baseline0 / Double(self.baseline_cnt),
                    self.LPF_baseline1 / Double(self.baseline_cnt),
                    self.LPF_baseline2 / Double(self.baseline_cnt),
                    self.LPF_baseline3 / Double(self.baseline_cnt),
                    self.LPF_baseline4 / Double(self.baseline_cnt),
                    self.LPF_baseline5 / Double(self.baseline_cnt),
                ]
            }
            
            self.data[0].append(raw660Left)
            self.data[1].append(raw805Left)
            self.data[2].append(raw660Right)
            self.data[3].append(raw805Right)
            self.data[4].append(raw660SS)
            self.data[5].append(raw805SS)

            self.rawUncorrected[0].append(values[8])
            self.rawUncorrected[1].append(values[7])
            self.rawUncorrected[2].append(values[11])
            self.rawUncorrected[3].append(values[10])
            self.rawUncorrected[4].append(values[14])
            self.rawUncorrected[5].append(values[13])

            self.ambient[0].append(ambientLeft)
            self.ambient[1].append(ambientRight)
            self.ambient[2].append(ambientSS)
            
           
            let dOD660Left = -log(raw660Left/baseline[2])  // Note- left and right order is reversed
            let dOD805Left = -log(raw805Left/baseline[3])
            
            let dOD660Right = -log(raw660Right/baseline[0])
            let dOD805Right = -log(raw805Right/baseline[1])
            
            let dOD660SS = -log(raw660SS/baseline[4])
            let dOD805SS = -log(raw805SS/baseline[5])
            
            let Hbo_left = (-7.6605 * dOD660Left + 33.6893 * dOD805Left) // MBLL assuming L=28mm, DPF=6, scale by 1E6
            let Hbr_left =  (8.7706 * dOD660Left + -3.3370 * dOD805Left) // MBLL assuming L=28mm, DPF=6, scale by 1E6
            
            let Hbo_right = (-7.6605 * dOD660Right + 33.6893 * dOD805Right) // MBLL assuming L=28mm, DPF=6, scale by 1E6
            let Hbr_right =  (8.7706 * dOD660Right + -3.3370 * dOD805Right) // MBLL assuming L=28mm, DPF=6, scale by 1E6
            
            let Hbo_SS = (-21.4495 * dOD660SS + 94.3300 * dOD805SS) // MBLL assuming L=10mm, DPF=6, scale by 1E6
            let Hbr_SS =  (24.5578 * dOD660SS + -9.3437 * dOD805SS) // MBLL assuming L=10mm, DPF=6, scale by 1E6
            
            self.data[6].append(Hbo_left)
            self.data[7].append(Hbr_left)
            self.data[8].append(Hbo_right)
            self.data[9].append(Hbr_right)
            self.data[10].append(Hbo_SS)
            self.data[11].append(Hbr_SS)
            
            if(self.MarkEvent){
                self.data[12].append(1)
                self.MarkEvent=false
            }else{
                self.data[12].append(0)
            }
            
            
            self.data_cnt = self.data_cnt + 1
        }
    }
    
  
}
