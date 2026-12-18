# MendiSereniBrainKit

Swift package containing the CoreBluetooth clients and signal-quality estimators for the Mendi
NIRS and Mendi-SereniBrain NIRS/EEG headsets.

## Use from an app

Add this package as a local Swift package dependency and link the `MendiSereniBrainKit` product.
Import it in Swift source:

```swift
import MendiSereniBrainKit

let nirs = MendiManager.shared
let eeg = EEGManager.shared
```

The managers start scanning when their CoreBluetooth central managers become powered on.
`MendiManager` publishes three channels of NIRS data, raw/ambient samples, connection status,
and the session baseline. `EEGManager` publishes SereniBrain EEG/accelerometer samples, battery,
and connection status. Call `startCollection()` and `stopCollection()` around an acquisition.

Mendi battery monitoring reads/notifies standard Battery Level (`2A19`) when available,
or its vendor ADC characteristic (`FC3EABB4-C6C4-49E6-922A-6E551C455AF5`).
`batteryStatus` exposes ADC millivolts, charging, and USB status. The voltage gauge maps
3,600–4,100 mV linearly to 0–100%, rounded and bounded, matching the publicly documented
[Mendi app conversion](https://docs.rs/mendi/latest/mendi/types/struct.BatteryReading.html#method.percentage).
A valid standard percentage takes priority over this voltage-derived estimate.
Battery state is cleared on disconnect/reconnect. Monitoring is independent of acquisition.

`NIRSQualityEstimator` and `EEGQualityEstimator` expose the existing Mendi/SereniBrain
10-second signal-quality criteria. Bluetooth permission text must be supplied by the consuming
app's Info.plist.
