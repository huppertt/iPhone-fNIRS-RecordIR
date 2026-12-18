//
//  MuseDevice.swift
//  MuseKit
//

import CoreBluetooth
import Foundation

/// A Muse BLE device discovered while scanning.
public struct MuseDevice: Identifiable, Hashable {
    public let id: UUID
    public let name: String
    public let rssi: Int

    /// Kept internal to MuseKit so callers can't construct/mutate peripherals directly; only
    /// `MuseCentralManager` needs the underlying `CBPeripheral` to connect.
    let peripheral: CBPeripheral

    init(peripheral: CBPeripheral, rssi: Int) {
        self.id = peripheral.identifier
        self.name = peripheral.name ?? "Muse Device"
        self.rssi = rssi
        self.peripheral = peripheral
    }

    public static func == (lhs: MuseDevice, rhs: MuseDevice) -> Bool {
        lhs.id == rhs.id
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

/// High-level connection lifecycle state for a Muse device.
public enum MuseConnectionState: Equatable {
    case idle
    case scanning
    case connecting
    case connected
    case checkingSignal(secondsRemaining: Int)
    case ready
    case failed(String)
}
