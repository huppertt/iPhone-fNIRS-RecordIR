// swift-tools-version: 5.9
import PackageDescription

/// MuseKit: a reusable Swift library for talking to a Muse S (Athena) headset over BLE and
/// decoding its raw sensor packets into EEG, optical (fNIRS/PPG), accelerometer/gyroscope, and
/// battery samples.
///
/// This is intentionally app-agnostic (no SwiftUI dependency) so it can be shared across
/// multiple Swift apps (e.g. `iOS_PsychoPy` and any future SBU Muse-based app) rather than living
/// inside a single app target.
///
/// The BLE protocol and decoding logic mirror the OpenMuse Python package
/// (`OpenMuse/OpenMuse/muse.py`, `OpenMuse/OpenMuse/decode.py`) byte-for-byte, so recordings and
/// on-the-wire behavior stay compatible with the existing OpenMuse-based analysis tooling.
let package = Package(
    name: "MuseKit",
    platforms: [
        .iOS(.v15),
        .macOS(.v12),
    ],
    products: [
        .library(name: "MuseKit", targets: ["MuseKit"])
    ],
    targets: [
        .target(name: "MuseKit"),
        .testTarget(name: "MuseKitTests", dependencies: ["MuseKit"]),
    ]
)
