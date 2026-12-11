/// Test-only loader for the host-built Rust bridge library.
///
/// Locates (and, when missing, builds) the `rust_lib_opentrail` cdylib
/// compiled for the *host* (x86_64 Linux) so integration tests can call the
/// real Rust core through dart:ffi. Nothing here is used by production
/// code: the app loads the library bundled by cargokit instead.
library;

import 'dart:io';

// ExternalLibrary lives in an implementation library of the runtime.
// ignore: implementation_imports
import 'package:flutter_rust_bridge/src/platform_types/_io.dart'
    show ExternalLibrary;

import 'package:opentrail/core_bridge/bridge.dart';

const String _libraryFileName = 'librust_lib_opentrail.so';

/// Directory that contains `librust_lib_opentrail.so`.
///
/// Resolution order:
/// 1. `OPENTRAIL_CORE_BRIDGE_LIB` — directory holding the library,
/// 2. `<repo root>/target/debug/` and `<repo root>/target/release/`, where
///    the workspace `cargo build` puts it (the repo root is found by
///    walking up from the test's working directory to the `Cargo.toml`
///    that declares the workspace).
///
/// Throws [StateError] when the library is still missing after a build
/// attempt, so a broken toolchain fails loudly instead of silently
/// skipping coverage.
Future<String> ensureHostBridgeLibrary() async {
  final override = Platform.environment['OPENTRAIL_CORE_BRIDGE_LIB'];
  if (override != null) {
    if (File('$override/$_libraryFileName').existsSync()) return override;
    throw StateError(
        'OPENTRAIL_CORE_BRIDGE_LIB=$override has no $_libraryFileName');
  }

  final repoRoot = _findWorkspaceRoot(Directory.current);
  final candidates = [
    '${repoRoot.path}/target/debug',
    '${repoRoot.path}/target/release',
  ];
  for (final dir in candidates) {
    if (File('$dir/$_libraryFileName').existsSync()) return dir;
  }

  // Not built yet: build the bridge crate (host target). This is the
  // `cargo build` of the bridge crate for x86_64 Linux; artifacts land in
  // <repo root>/target/.
  final build = await Process.run(
    'cargo',
    const ['build', '-p', 'rust_lib_opentrail'],
    workingDirectory: repoRoot.path,
  );
  if (build.exitCode != 0) {
    throw StateError('cargo build -p rust_lib_opentrail failed:\n'
        '${build.stdout}\n${build.stderr}');
  }
  for (final dir in candidates) {
    if (File('$dir/$_libraryFileName').existsSync()) return dir;
  }
  throw StateError('built the bridge crate but could not find '
      '$_libraryFileName under ${repoRoot.path}/target');
}

/// Initializes the bridge against the host-built library. Must be called
/// before any bridge API call, exactly once per test process.
Future<void> initHostBridge() async {
  final dir = await ensureHostBridgeLibrary();
  await RustLib.init(
    externalLibrary: ExternalLibrary.open('$dir/$_libraryFileName'),
  );
}

Directory _findWorkspaceRoot(Directory start) {
  var dir = start;
  while (true) {
    final cargo = File('${dir.path}/Cargo.toml');
    if (cargo.existsSync() &&
        cargo.readAsStringSync().contains('[workspace]')) {
      return dir;
    }
    final parent = dir.parent;
    if (parent.path == dir.path) {
      throw StateError(
          'no Cargo workspace found above ${start.path} (expected the '
          'OpenTrail repo root with the [workspace] Cargo.toml)');
    }
    dir = parent;
  }
}
