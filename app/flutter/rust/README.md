# The Rust core bridge (`rust/`)

This crate (`rust_lib_opentrail`) is the **only crate the generated
flutter_rust_bridge code sees**: `src/api/mod.rs` exposes flat functions
that delegate to `opentrail_core::ffi_api`, and `flutter_rust_bridge_codegen
generate` produces the Dart side under `../lib/core_bridge/` and the glue
`src/frb_generated.rs` here.

The crate is a member of the repository workspace, so the root gates
(`cargo fmt --all -- --check`, `cargo clippy --workspace --all-targets --
-D warnings`, `cargo test --workspace`) cover it too.

## What the bridge exposes

* `core_version()` — version of the OpenTrail core (startup log only).
* `verify_signed_manifest(manifest_json, signature_hex)` — Ed25519
  verification against the release key compiled into the core
  (`core/opentrail-core/src/manifest.rs`).
* `load_graph_from_otg_bytes(bytes: Vec<u8>)` — parse `.otg` bytes into a
  routing graph (the Dart side passes bytes without an extra copy; the
  FFI layer hands over an owned vector).
* `snap_to_trail(handle, lat, lon, max_distance_m)`.
* `route_on_trail(handle, from_lat, from_lon, to_lat, to_lon, profile)`.
* `release_resource(handle)` — free a graph/DEM handle.
* `set_dev_http_mirrors_allowed(bool)` — enables the developer relaxation
  that lets *verified* manifests name plain `http` mirrors on
  private-network hosts (local pack hosting). Carries no key material;
  the app calls it only when built with
  `--dart-define=OPENTRAIL_DEV_HTTP_MIRRORS=true`.

The release-key test seam (`set_release_key_for_test`) is **not** exposed
here, and no signing function is: the app never sees key material, and the
host integration test therefore covers the reject path end to end (the
accept path is covered by the core's own unit tests).

## Regenerating the bindings

```sh
cd app/flutter
flutter_rust_bridge_codegen generate   # reads flutter_rust_bridge.yaml
dart run build_runner build            # freezed code for generated classes
```

Never edit `lib/core_bridge/` (except `bridge.dart`, a small hand-written
facade) or `rust/src/frb_generated.rs` by hand.

## Android

No manual steps: `rust_builder/` is a Flutter FFI plugin backed by
[cargokit](https://fzyzcjy.github.io/flutter_rust_bridge/manual/integrate/builtin),
which invokes cargo during the normal Gradle build. `flutter build apk`
therefore compiles `rust/` per ABI automatically (arm64-v8a and x86_64
included; cargokit installs a missing Rust toolchain target via rustup on
first use).

To compile the same library by hand (e.g. for a check without Gradle):

```sh
cargo ndk -t arm64-v8a -t x86_64 -o /tmp/opentrail-ndk-out \
    build --release -p rust_lib_opentrail
```

## iOS (not built on this machine — verified by inspection only)

Cargokit also drives iOS: `rust_builder/ios/rust_lib_opentrail.podspec`
runs `cargokit/build_pod.sh ../../rust rust_lib_opentrail` during the
Xcode/Pods build and force-loads the produced static library, so a normal
`flutter build ios` on a Mac with the Rust iOS targets installed needs no
extra steps. Ensure the targets exist once on the Mac:

```sh
rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios
```

For a manual, Flutter-independent build of a device+simulator universal
static library, `build_ios.sh` in this directory does the `cargo build`
calls and the `lipo` merge:

```sh
./build_ios.sh   # writes build/ios/librust_lib_opentrail_universal.a
```
