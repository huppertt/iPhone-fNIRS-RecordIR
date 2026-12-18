# fNIIRS RecordIR

An iOS app for collecting and reviewing fNIRS, EEG, and cognitive-task recordings.
It is built with SwiftUI and SwiftData and supports Mendi/SereniBrain and Muse
devices through the local `MendiSereniBrainKit` and `MuseKit` packages.

The app stores profiles, session metadata, recordings, and summaries on-device.
Users can export a profile ZIP to a computer on the same trusted private Wi-Fi
network or share a summary PDF. The local transfer and ZIP are not encrypted.
See [the developer guide](Documentation/Developer_Architecture_Guide.md) for
architecture, device behavior, interpretation cautions, and build instructions.

## Project layout

| Path | Responsibility |
| --- | --- |
| `fNIIRSRecordIR/` | SwiftUI screens, acquisition, analysis, persistence, and export |
| `fNIIRSRecordIRTests/` | App tests |
| `MendiSereniBrainKit/` | Local Mendi fNIRS and SereniBrain EEG package |
| `MuseKit/` | Local Muse device package |
| `Documentation/` | Developer guide and device BLE protocol notes |

## Build and test

Open `fNIIRSRecordIR.xcodeproj` in Xcode and build the `fNIIRSRecordIR` scheme.
To run the app tests from Terminal:

```sh
xcodebuild -project fNIIRSRecordIR.xcodeproj \
  -scheme fNIIRSRecordIR \
  -destination 'platform=iOS Simulator,name=iPhone 17' test
```

Hardware behavior requires supported physical devices; a simulator build does
not validate Bluetooth capture.

## Interpretation and privacy

This app is for general wellness and research-style data collection, not medical
diagnosis or treatment. Signal estimates may be missing, noisy, or affected by
device fit, motion, and other factors. Do not treat measurements as clinical
facts or guaranteed trends. Recordings remain local unless the user exports or
shares them.

## License and acknowledgments

This project is distributed under the [BSD 3-Clause License](LICENSE).
Third-party packages may have separate terms. MuseKit builds on
[OpenMuse](https://github.com/DominiqueMakowski/OpenMuse); protocol research
also acknowledges [amused-Py](https://github.com/Amused-EEG/amused-py) and
[MuseAthenaDataformatParser](https://github.com/AbosaSzakal/MuseAthenaDataformatParser).
