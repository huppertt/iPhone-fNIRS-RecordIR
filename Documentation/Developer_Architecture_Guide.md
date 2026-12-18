# fNIIRS RecordIR: developer architecture and handover

For an end-user walkthrough, see the [user guide](fNIIRS_RecordIR_User_Guide.docx).

The app is a general-wellness/research-style tool, **not a validated diagnostic
device**. Signal-quality thresholds, optical calibration, flow, oxygenation,
statistical maps, and cognitive scores must not be presented as clinical facts.
Keep the existing limitations and warnings when changing the UI or analysis.

## 1. Start here

1. Read the [screen and navigation map](#3-screens-and-navigation) and the
   [recording walkthrough](#5-acquisition-and-analysis).
2. Read [device dependencies](#2-project-and-dependencies), then the relevant
   [Mendi protocol](Mendi_fNIRS_BLE_Protocol.md) or
   [MUSE protocol](MUSE_fNIRS_BLE_Protocol.md). Those describe the implemented
   protocols and their evidence and uncertainties, not official vendor guarantees.
3. Before changing analysis, read [measurement cautions](#6-signals-quality-and-interpretation),
   the analysis files, and the detailed notes in the [README](../README.md).
4. Before changing data models, exports, or deletion, read
   [persistence and privacy](#7-persistence-reports-and-transfer), and test with
   existing and new recordings from more than one profile.
5. See [building and testing](#9-build-test-and-handover-checklist).

### fNIRS and EEG in plain language

* **fNIRS** shines near-infrared light into tissue and measures light reaching
  detectors. Light intensity changes can be converted into estimates of changes
  in oxygenated and deoxygenated hemoglobin, usually abbreviated **HbO2** and
  **HbR**. The signals include scalp and other systemic contributions, not just
  cortical changes. Optical channels use distinct wavelengths and
  source-detector separations.
* **Long-separation** channels are more sensitive to deeper tissue than **short**
  channels, but neither measures cortex exclusively. Short channels can help
  model superficial/systemic contributions; they are not interchangeable with
  long channels.
* **EEG** measures electrical potentials. Alpha and beta are frequency bands;
  power ratios and task effects are computed estimates, not direct images of
  localized neural activity. The Brain Recorder's SereniBrain values are raw ADC
  units, not documented microvolts. MUSE EEG uses a different scale and
  multiple electrodes. Never apply one device's thresholds or units to the other.
* Pulse-related fluctuations in optical signals are used for heart rate, HRV,
  oxygenation and a flow **proxy**. They are systemic/derived measures, not
  independent clinical measurements. Missing or rejected data is not zero.

## 2. Project and dependencies

```mermaid
flowchart LR
    UI["SwiftUI views and NavigationStack"] --> Controllers["Quality, quick/task and live controllers"]
    Controllers --> Mendi["MendiSereniBrainKit\nMendiManager + EEGManager"]
    Controllers --> Muse["MuseKit\nMuseManager"]
    Mendi --> BLE["CoreBluetooth / physical devices"]
    Muse --> BLE
    Controllers --> Files["Versioned session.json"]
    Controllers --> Analysis["SessionSummaryAnalyzer + TaskGLMAnalyzer"]
    Analysis --> Files
    Controllers --> DB["SwiftData models"]
    Files --> Review["Summary, review and PDF"]
    DB --> Review
    DB --> Transfer["Profile ZIP + temporary local HTTP server"]
    Files --> Transfer
    Transfer --> ZIP["ZIPFoundation"]
```

| Component | Location and contract |
| --- | --- |
| iOS application | [fNIIRSRecordIR.xcodeproj](../fNIIRSRecordIR.xcodeproj/project.pbxproj), scheme/target `fNIIRSRecordIR`; [MyApp.swift](../fNIIRSRecordIR/MyApp.swift) creates the SwiftUI `WindowGroup` and SwiftData container. |
| Mendi + SereniBrain | [MendiSereniBrainKit](../MendiSereniBrainKit/Package.swift) is **inside** this repository; package product `MendiSereniBrainKit`. Mendi is the optical board; SereniBrain is the separate EEG board. The app combines them as Brain Recorder when both are available. |
| MUSE | [MuseKit](../MuseKit/Package.swift) is a local Swift package inside this repository, referenced by the project as `MuseKit`. It contains the source and tests copied from the original shared package, including its local changes. |
| ZIPFoundation | Remote Swift package [pinned in Package.resolved](../fNIIRSRecordIR.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved) to version `0.9.21`, revision `e7048f0569f0ba37df26f8357f560b9d25e9a284`; used by `ProfileDataPackage` to create profile ZIP archives. A package cache is machine-local, not part of this repository. |
| Apple frameworks | SwiftUI and SwiftData for UI/persistence, CoreBluetooth for BLE, Network for local transfer, UIKit for platform UI/PDF sharing. The Bluetooth usage description is in the Xcode project; local-network and Bonjour declarations are in [ExportInfo.plist](../ExportInfo.plist). Hardware behavior cannot be validated by simulator alone. |
| Assets | [Assets.xcassets](../fNIIRSRecordIR/Assets.xcassets) contains the app icon, brain/head illustrations and task artwork. SwiftUI also draws charts, overlays and the heart. These images are visualizations, not measured anatomical scans. |

Both local packages declare Swift tools 5.9 and iOS 15 minimums, but the **app**
target currently overrides the iOS deployment target to **26.1**. Project-level
settings also contain 27.0; inspect the resolved target build settings when
changing configurations. The package minimum does not determine the app minimum.

### BLE/device selection as implemented

`CaptureDevice` in [AppModels.swift](../fNIIRSRecordIR/AppModels.swift) is the
persisted device identifier and owns `includesFNIRS`, `includesEEG` and
`usesMuseKit`. New selections are assembled by `mendiDeviceOptions` and
`DeviceSelectionScreen`:

| Detected/connected | New choice(s) currently offered |
| --- | --- |
| Mendi only | `mendiNIRS`: Brain Recorder (NIRS ONLY) |
| SereniBrain only | `mendiEEG`: Brain Recorder (EEG ONLY) |
| Both Mendi and SereniBrain | `mendiSereniBrain`: Brain Recorder (NIRS-EEG) **only**, not three separate choices |
| MUSE Athena | `museFNIRSEEG`: MUSE fNIRS-EEG device **only** |
| No compatible device | Rescan and profile-associated cognitive tasks without a device |

Choices from the Brain Recorder and MUSE families can coexist. A sole available
choice is selected implicitly; Start Session still requires the selected
hardware to be connected. MUSE's detected headset must be explicitly connected.
Rescan remains available. Older `muse`, `museFNIRS` and `museEEG` cases remain
decodable for historical data but are not new connection choices. Do not remove
or rename raw enum cases without a migration. See
[DeviceSelectionTests.swift](../fNIIRSRecordIRTests/DeviceSelectionTests.swift).

`MendiManager.shared` and `EEGManager.shared` own the Brain Recorder streams;
`DeviceRuntime.muse` owns the app's `MuseManager`. They are long-lived observable
objects, not per-screen mock devices. The app requests the chosen modalities
when starting capture. Check connection, lifecycle, timers, backgrounding and
stop/error paths when changing ownership.

The in-repository MuseKit was copied from an external checkout at HEAD
`2bf4c3f1ce660fd76db06f1c7a66b120870e79bf`, including uncommitted source and
test changes that were present there. That commit alone does not reproduce this
copy. The two copies are independent: changes in one are not automatically
applied to the other. The app repository's history, not the ZIPFoundation pin,
now versions this copy.

MuseKit identifies portions of its protocol/parser implementation as ports of
[OpenMuse](https://github.com/DominiqueMakowski/OpenMuse). The local OpenMuse
package metadata declares an MIT classifier, but the inspected source did not
include a license text or copyright notice. Confirm the applicable license and
attribution requirements before redistributing this package.

## 3. Screens and navigation

The app is one SwiftUI `WindowGroup` / `NavigationStack`, not a collection of
UIKit storyboard scenes. `ContentView` and the private `AppRoute` enum in
[AppFlowViews.swift](../fNIIRSRecordIR/AppFlowViews.swift) carry profile/session
IDs, device, and quality context through destinations. Views call closures back
to the root rather than creating a separate global router.







### Screen reference images

These are reduced copies of the **Demo User** illustrations embedded in the
existing Word user guide, not new screenshots of the connected phone. They are
layout references, not promises of current labels, available devices, values,
or identical screen state. For example, device labels/options have changed
since the guide was made. Values and dates are examples, not validation data.
The guide has task-selection/level images, but does not show every possible
gameplay, error, confirmation, and sheet state.













## 4. Swift source inventory

All app source files below are compiled into the `fNIIRSRecordIR` target via its
filesystem-synchronized group. They are files in one application module, not
independently versioned Swift modules.



## 5. Acquisition and analysis

### Quality check

`SignalCheckController.start(device:)` starts a ten-second check. For Mendi it
polls fNIRS samples for a rate, stops collection, evaluates left/right long and
short channels plus ambient-light contamination, and establishes an fNIRS
session baseline when possible. For SereniBrain it runs
`EEGQualityEstimator`; the relaxed combined-device target applies **only** if
all fNIRS channels pass and no ambient contamination is reported. A missing
or failing fNIRS check must not unlock that relaxed threshold.

MUSE's manager runs its own quality check. The app maps the report to selected
modalities and groups contact feedback for display; grouping must not weaken
the underlying per-channel gate. A user can retry or explicitly continue with a
warning; the quality outcome travels with subsequent recordings. Canceling a
check stops the Brain Recorder collection or disconnects MUSE.

### Quick scan or hardware-backed cognitive task

1. `QuickSessionController.start` checks the required connections and starts
   the managers. The ordinary quick scan is 120 seconds; cognitive task screens
   manage task duration and submit their performance object. For MUSE,
   `startRecording` prepares the recording and an explicit `.startAcquisition`
   event opens the package's sample-writing gate.
2. `finish` stops acquisition. Brain Recorder data are read from manager arrays;
   MUSE uses `MuseRecordFlags`, records to temporary CSV files, and imports
   `optics.csv` / `eeg.csv` into the app's recording JSON. Temporary MUSE files
   are removed after the JSON copy; cleanup failures are surfaced.
3. Each task records phase/trial timing and results. The task result is embedded
   in the recording; `SessionSummaryAnalyzer.analyzeTask` aligns task and
   recording start times and constructs series for `TaskGLMAnalyzer`. A task
   rest-period summary is computed separately. Non-task scans get a whole-scan
   summary.
4. Raw signals, metadata, optional analysis, and any analysis error are saved
   in `session.json`. The `RecordingSession` SwiftData record points to the
   file for each collected modality and stores summary/task JSON for review.
   The same JSON file can back both paths.

Mendi JSON records nominal fNIRS 31.2 Hz and SereniBrain EEG 250.12 Hz and
constructs their time axes from sample indices. MUSE JSON uses the timestamps in
the imported CSV and estimates the sample rate from those times. Those clocks
are not a hardware synchronization guarantee: inspect actual timing and
alignment before changing cross-modal analyses.

### Live and device-free paths

* `LiveBrainController` starts the same managers, refreshes a rolling
  30-second metric window, and pauses the stream on pause. `LiveBrainRecording`
  validates and concatenates resumed segments on a pause-free time axis; it
  records missing-modality warnings and attempts a summary without discarding
  available samples when analysis fails. A live recording must be saved.
* A device-free task uses the same task controllers and performance models but
  calls `saveCognitiveOnlySession`: it saves a profile/session-associated
  `RecordingSession` with performance JSON and **no physiological recording**.
  Do not assume every `RecordingSession` has a `session.json`.

### Task model

The task controllers track active/rest phase starts and durations and trial-level
responses, correctness and timing. `TaskGLMAnalyzer` constructs an active-phase
boxcar convolved with its canonical HRF. It resamples fNIRS to 4 Hz, includes
matching short-separation nuisance signals where available, and fits AR-IRLS
with Huber weighting and BIC-selected autoregressive prewhitening. EEG uses
alpha/beta power time courses with available short-channel regressors. It
reports coefficients, statistics, warnings and, where possible, joint
HbO2/HbR estimates. These are experimental model outputs; changes to task timing,
clock alignment, bands, nuisance regressors or fit parameters can change results
even when the UI looks unchanged.

## 6. Signals, quality and interpretation



See the README's sections on recording summaries, provisional optical calibration,
task activity and signal-quality notes for coefficients, schema history and
additional validation limitations.

## 7. Persistence, reports and transfer

### Model relationships and files



These are UUID associations, not declared SwiftData relationship properties.
Always filter by profile ID as well as session/recording ID. Profiles and their
history are local to the app; they are not password-protected accounts.
`RecordingSession.recordingClassification` includes legacy heuristics for
records without an explicit kind. Preserve these behaviors during migrations.

Hardware recording file location under the app Documents directory:

```text
fNIIRSRecordings/<profile UUID>/<participant-session UUID>/<recording UUID>/session.json
fNIIRSRecordings/<profile UUID>/Live/<recording UUID>/session.json  # live without participant session
```

The Codable `RecordingDataFile` is currently **format version 2**, dates are
ISO 8601, and writes are atomic. `RecordingSignalData` stores
`sampleRateHz`, `timeSeconds`, and named arrays of sample values. Optional
fields include each modality, summary and analysis errors, cognitive performance,
GLM output and recording kind. `SessionSummaryMetrics` has its own **schema
version 5**; format version, summary schema version and profile-export version
are distinct. Never treat a missing value as zero, or reinterpret old enum
raw values, columns, time axes or calibration without a compatibility plan.
Back up real data before testing schema or deletion changes.

### Two different exports

* `SummaryReportDocument` / `SummaryReportExporter` generate a readable PDF
  from a recording, daily session or weekly review; the system share sheet
  chooses its destination. It is not a raw-data backup.
* `ProfileDataSnapshot` filters profile, participant-session, and recording data to one profile.
  `ProfileDataPackage` makes `ProfileData/profile.json` (format 1),
  `manifest.json` listing files and missing references, and a `data/` tree
  containing that profile's available files, then creates a ZIP using
  ZIPFoundation. It checks paths and rejects symlinks. `LocalProfileTransfer`
  serves it over a temporary Wi-Fi HTTP listener, requires the displayed
  eight-digit code, and expires after ten minutes.

The ZIP and HTTP connection are **not encrypted**; a code is not encryption.
Use only a trusted private network, and treat both PDF and ZIP as sensitive.
Do not expose data to third parties without authorization. The transfer is not
a cloud sync or a profile import feature. Verify privacy/permission and cleanup
behavior before changing it.

## 8. Package source map

### MendiSereniBrainKit

| Source | Responsibility |
| --- | --- |
| [MendiManager.swift](../MendiSereniBrainKit/Sources/MendiSereniBrainKit/MendiManager.swift) | Mendi Bluetooth discovery, connection, streaming, optical samples, baseline and recording buffers. |
| [SereniBrainManager.swift](../MendiSereniBrainKit/Sources/MendiSereniBrainKit/SereniBrainManager.swift) | `EEGManager`: SereniBrain connection, data collection and EEG samples. |
| [SereniBrainProtobuf.swift](../MendiSereniBrainKit/Sources/MendiSereniBrainKit/SereniBrainProtobuf.swift) | Protobuf-related SereniBrain decoding. |
| [MendiSignalQuality.swift](../MendiSereniBrainKit/Sources/MendiSereniBrainKit/MendiSignalQuality.swift) | NIRS and EEG quality estimators and thresholds, ambient checks and optical-related calculations. |
| [EEGSignalFilter.swift](../MendiSereniBrainKit/Sources/MendiSereniBrainKit/EEGSignalFilter.swift) | Shared robust EEG filtering used by app analysis. |
| [MendiBatteryStatus.swift](../MendiSereniBrainKit/Sources/MendiSereniBrainKit/MendiBatteryStatus.swift) | Battery status representation and formatting. |

Mendi's optical decoder maps protobuf fields 8–16 into three wavelength/ambient
triplets, subtracts each ambient reference with an intensity floor and computes
hemoglobin-related series. SereniBrain's `decode_eeg` currently requires at
least 92 bytes and reads ten signed 24-bit values plus sample counters from a
frame. Packet length alone does not establish correct firmware framing or
signal quality. The existing SereniBrain start and stop command byte arrays are
identical; their methods differ in notification and collection handling.
Do not assume those command bytes are distinct, or alter them without checking
the exact device/firmware and repeated start/stop behavior. The generic
protobuf parser also does not fully skip unsupported wire-type payloads; treat
unrecognized or malformed traffic as a separate validation concern.

See [package README](../MendiSereniBrainKit/README.md) and
[package tests](../MendiSereniBrainKit/Tests/MendiSereniBrainKitTests/MendiSereniBrainKitTests.swift).

### MuseKit

The app integrates through `MuseManager`, not directly through individual BLE
parsers. Look in [MuseKit/Sources/MuseKit](../MuseKit/Sources/MuseKit/):

| File(s) | Responsibility |
| --- | --- |
| `MuseDevice.swift`, `MuseCentralManager.swift`, `MuseBLEProtocol.swift` | Public manager/device state, BLE discovery/connection and protocol commands. |
| `MusePacketParser.swift`, `MuseSensorConfig.swift`, `MuseSampleDecoder.swift`, `MuseStreamDecoder.swift` | Packet framing, sensor configuration, decoding and stream processing. |
| `MuseRecordingWriter.swift`, `MuseTaskConfiguration.swift`, `MuseEventMarkType.swift` | Stream recording, requested modalities/configuration and event markers. |
| `MuseSignalQuality.swift` | MUSE-specific contact/quality and optical-calibration estimators used by the app. |
| `MuseDSP.swift`, `MuseRealtimeProcessing.swift`, `MuseKalmanGLM.swift` | DSP and optional realtime/model processing facilities; distinguish package facilities from the separate app `TaskGLMAnalyzer`. |

The original external package may also be used by other apps, but this repository
contains a separate copy. Protocol handling, recording units, EEG channel names,
optical mappings and time axes are integration contracts, not implementation details
that can be changed independently.

## 9. Build, test and handover checklist

1. Provide the repository with both local Swift packages, and resolve
   ZIPFoundation at the committed pin. Do not assume DerivedData or a local
   SwiftPM cache transfers. Confirm OpenMuse attribution and redistribution
   requirements before sharing MuseKit.
2. Use Xcode with an iOS SDK compatible with the target settings. Check the
   resolved app/test deployment targets and set a development team/provisioning
   appropriate for the recipient's device. The previously used Xcode 26.1.1
   supports app target iOS 26.1; do not infer compatibility with all installations.
3. From the repository root, build and run tests:

   ```sh
   xcodebuild -project fNIIRSRecordIR.xcodeproj -scheme fNIIRSRecordIR \
     -configuration Debug -destination 'generic/platform=iOS Simulator' build

   swift test --package-path MendiSereniBrainKit \
     --build-path /tmp/fNIIRSRecordIR-MendiSereniBrainKit-Test

   swift test --package-path MuseKit \
     --build-path /tmp/fNIIRSRecordIR-MuseKit-Test

   xcodebuild -project fNIIRSRecordIR.xcodeproj -scheme fNIIRSRecordIR \
     -destination 'id=<simulator-or-device-UDID>' \
     -only-testing:fNIIRSRecordIRTests test
   ```

   If Xcode reports stale missing `.pcm` files, retry with a fresh
   isolated derived-data/module-cache directory rather than deleting shared
   caches. If a package product is missing, verify package resolution, pin,
   connectivity and the local package path before changing dependencies.
4. App tests in [fNIIRSRecordIRTests](../fNIIRSRecordIRTests) cover device choices,
   summaries/optical calibration, live recordings, profile isolation, review,
   badges, reports and transfer. They do not replace device testing.
5. On real supported devices, verify Bluetooth permission, discovery, connect,
   rescan, quality pass/fail/retry/override, Mendi-only, SereniBrain-only,
   combined Brain Recorder and MUSE. Exercise start/stop, disconnect, short and
   noisy recordings, and background interruption. The current availability
   matrix above determines which modes can be newly selected.
6. Exercise a quick scan, live pause/resume/save, each cognitive task with and
   without hardware, a second profile, session selection, daily/weekly review,
   missing EEG, PDF, ZIP manifest and deletion. Confirm saved raw data and
   profile associations; do not overwrite or export a real user's data just to
   test.
7. When changing a measurement, add focused tests with synthetic and
   appropriately consented, independently checked device data; document units,
   sampling, calibration, algorithm/schema version and uncertainty. Compare old
   and new results and maintain backward compatibility. Never claim clinical
   validation from a software test or a single successful recording.

For code navigation, begin with a screen's `AppRoute`, follow its controller's
start/stop and save path, then follow `RecordingSession` into review/export.
For a signal discrepancy, trace the original sample, time axis, quality decision,
conversion, derived value and display separately before changing any threshold.
