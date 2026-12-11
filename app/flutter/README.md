# OpenTrail Flutter app

Free, privacy-first, offline-first outdoor navigation. Zero telemetry, zero
paywalled features, forever.

The Rust core (`../../../core/opentrail-core`) is connected through
flutter_rust_bridge: the bridge crate lives in `rust/` (see `rust/README.md`)
and the generated Dart bindings in `lib/core_bridge/`. The manifest signature
verifier, routing, and elevation fusion all run in the Rust core via FFI.

## Building

```sh
flutter pub get
flutter build apk --debug          # Android, includes the Rust core
```

The Rust library is compiled per ABI by cargokit during the Gradle build
(see `rust/README.md`).

## Developer flag: local pack hosting over plain http

The pack downloader requires `https` mirrors — production behavior, unchanged
by default. While developing packs on your own machine you can serve them over
plain `http` on the local network (e.g. `python3 -m http.server 8000`). To let
the app download from such a mirror, build with:

```sh
flutter build apk --debug \
    --dart-define=OPENTRAIL_DEV_HTTP_MIRRORS=true
```

Install and run on a connected phone:

```sh
flutter install --debug \
    --dart-define=OPENTRAIL_DEV_HTTP_MIRRORS=true
```

With the flag set, and **only** then, plain `http` mirror URLs are allowed for
private-network hosts only: loopback, `10.0.2.2` (the emulator's host alias),
and `192.168.*`, `10.*`, `172.16–31.*` addresses. DNS names are never
accepted. The manifest must still verify against the release key pinned in the
Rust core, and every pack file must still match its manifest SHA-256 — the
flag only relaxes *which mirror URLs a verified manifest may name*, for hosts
on your own network. Without the flag, behavior is identical to production.

Note the Rust core applies the same private-host rule when validating a
verified manifest (`set_dev_http_mirrors_allowed` in `core/opentrail-core/src/
manifest.rs`), so a signed manifest naming a public `http` mirror is rejected
in every build.
