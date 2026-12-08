# iOS — planned native bridge layout (Phase 2)

This directory currently contains only this README; the Flutter iOS host
project will be generated with `flutter create --platforms ios .` inside
`app/flutter/` in Phase 2. The layout below documents the planned structure
so the architecture stays reviewable now.

```
app/ios/
└── Runner/                          # Flutter iOS host (flutter create)
    ├── Runner/
    │   ├── NativeBridge/
    │   │   ├── LocationService.swift   # CLLocationManager: background
    │   │   │                           # location updates, accuracy gating
    │   │   ├── MotionService.swift     # CoreMotion: barometer, accelerometer,
    │   │   │                           # step detection (stationary gating)
    │   │   ├── TrackingService.swift   # background task mgmt, sensor fan-in,
    │   │   │                           # backcountry radio-silence mode
    │   │   └── RustBridge/             # flutter_rust_bridge bindings to
    │   │                               # core/opentrail-core
    │   └── Info.plist                  # background-mode entitlements:
    │                                   # location, processing
    └── ...
```

## Key decisions

- **Background tracking** lives in Swift (`CLLocationManager` +
  `CoreMotion`) because Flutter cannot do it with the screen off. Events are
  streamed to the shared Rust core (`opentrail-core`) via flutter_rust_bridge
  for snapping, elevation fusion, and off-route detection.
- **Turn navigation** integrates [Ferrostar](https://github.com/stadiamaps/ferrostar)
  (BSD-3-Clause) — a Rust navigation core with first-party Swift bindings —
  added via Swift Package Manager.
- **Vault key wrapping**: the SQLCipher key is wrapped by the iOS Keychain
  with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` (never synced).
- **Backups**: the vault is excluded from iCloud/device backups with
  `NSURLIsExcludedFromBackupKey`; location history must never leak to cloud.
- The `Info.plist` declares `location` and `processing` background modes;
  "Always" location permission is requested only when the user enables
  recording, never at first launch.
