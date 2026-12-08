# Android — planned native bridge layout (Phase 2)

This directory currently contains only this README; the Flutter Android host
project will be generated with `flutter create --platforms android .` inside
`app/flutter/` in Phase 2. The layout below documents the planned structure
so the architecture stays reviewable now.

```
app/android/
└── app/
    └── src/main/
        ├── kotlin/com/opentrail/
        │   ├── bridge/
        │   │   ├── LocationTrackingService.kt  # ForegroundService, type
        │   │   │                               # `location`, persistent
        │   │   │                               # notification
        │   │   ├── FusedLocationSource.kt      # FusedLocationProviderClient
        │   │   ├── MotionService.kt            # SensorManager: barometer,
        │   │   │                               # accelerometer, step detector
        │   │   └── RustBridge.kt               # flutter_rust_bridge bindings
        │   │                                   # to core/opentrail-core
        │   └── onboarding/
        │       └── BatteryOptimizationActivity.kt  # per-OEM exemption flow
        └── AndroidManifest.xml
            # android:allowBackup="false"
            # foregroundServiceType="location"
```

## Key decisions

- **Background tracking** runs as a `ForegroundService` with
  `foregroundServiceType="location"` and a mandatory visible notification
  (Android requirement); Flutter cannot do this with the screen off.
- **OEM hardening**: aggressive vendors (Xiaomi, Samsung, etc.) kill
  foreground services. Controls: battery-optimization exemption onboarding,
  WorkManager resumption, and documented per-OEM guidance.
- **Turn navigation** integrates [Ferrostar](https://github.com/stadiamaps/ferrostar)
  (BSD-3-Clause) via its Kotlin bindings (Maven artifact), driven by the
  shared Rust core for trail snapping and off-route hysteresis.
- **Vault key wrapping**: the SQLCipher key is wrapped by Android Keystore
  (StrongBox/TEE when available), non-exportable.
- **Backups**: `android:allowBackup="false"` in the manifest — the encrypted
  location history vault must never silently sync to Google cloud.
- **Accelerometer discipline**: sensor events are used for step/stillness
  detection only. Raw double integration is never used for position or
  elevation (error compounds catastrophically).
