# SURG3

A native macOS app for accurate, live Mac charging and battery power telemetry, with a minimal Apple-style interface, a menu bar readout, and plug/unplug animations.

![macOS 13+](https://img.shields.io/badge/macOS-13%2B-blue) ![Swift](https://img.shields.io/badge/Swift-5.9-orange) ![License: MIT](https://img.shields.io/badge/license-MIT-green)

## What it shows

- **Live watts** with a 240° arc gauge, 1-second sampling, and a 5-sample median filter
- **Voltage / current / temperature** from the battery telemetry
- **Charging state** and signed battery power (charging vs. draining)
- **Adapter details** when IOKit/IOPS exposes them (name, watts, protocol where available)
- **15m / 60m history chart** and a key/value spec table
- **Sessions** with CSV export
- **Hardware** tab with the system/battery/adapter details macOS actually reports
- **Menu bar popover** with live watts, V/A/temp, and a mini sparkline
- **Plug in / plug out animations** that morph the wattage number into a bolt or battery icon

## Accuracy

SURG3 reads `AppleSmartBattery` from IOKit and computes:

```
battery-side watts = voltage (mV) × instantAmperage (mA)
```

That is the power at the battery, not wall power. Charging losses, adapter efficiency, and per-app power are not exposed by this telemetry, so SURG3 does not invent those numbers. Adapter values are cross-checked with `IOPSCopyExternalPowerAdapterDetails()` and only real exposed values are displayed.

No `powermetrics`, no sudo, no background helper, and no network access.

## Requirements

- macOS 13 or later
- Apple Silicon or Intel (the release binary is universal)

## Install

1. Download `SURG3.dmg` (or `SURG3.zip`) from the [latest release](../../releases/latest).
2. Open the DMG and drag **SURG3.app** to Applications.
3. Launch it. It is ad-hoc signed; if Gatekeeper blocks the first launch, right-click the app and choose **Open**, or run:

   ```bash
   xattr -d com.apple.quarantine /Applications/SURG3.app
   ```

## Build from source

Requires Xcode Command Line Tools or Xcode with Swift 5.9+.

```bash
git clone https://github.com/J4YJA7/SURG3.git
cd SURG3
./scripts/build_app.sh 1.0.0
```

The script produces a self-contained universal app plus distributable archives in `dist/`:

- `dist/SURG3.app`
- `dist/SURG3.zip`
- `dist/SURG3.dmg`

For a plain development build:

```bash
swift build -c release
```

## Project layout

```
SURG3/
├── Sources/SURG3/main.swift   # telemetry, UI, animations, sessions, menu bar
├── iconbuild/AppIcon.iconset  # app icon source
├── scripts/build_app.sh       # builds + signs + packages the .app
└── Package.swift
```

## License

MIT. See [LICENSE](LICENSE).
