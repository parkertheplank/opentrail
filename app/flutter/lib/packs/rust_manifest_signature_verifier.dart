/// Production [ManifestSignatureVerifier] backed by the Rust core over
/// flutter_rust_bridge.
///
/// The verifier calls `ffi_api::verify_signed_manifest` through the bridge
/// (`lib/core_bridge/`); the release verifying key is compiled into the
/// Rust core and never travels through Dart. Fails closed: any bridge
/// error, missing native library, or `ok != true` outcome means the
/// manifest is **not** verified, so the download flow refuses it.
///
/// Logging never contains manifest contents or keys — only outcomes and the
/// core version.
library;

import 'package:flutter/foundation.dart'
    show debugPrint, kDebugMode, visibleForTesting;

import '../core_bridge/bridge.dart' as bridge;
import 'manifest_signature_verifier.dart';
import 'pack_manifest.dart';

/// Whether this build enables the developer relaxation for local pack
/// hosting (plain `http` mirrors on private-network hosts). Production
/// builds never set it, so their behavior is unchanged.
const bool kDevHttpMirrors = bool.fromEnvironment('OPENTRAIL_DEV_HTTP_MIRRORS');

/// Self-check probe for debug builds: a syntactically valid manifest whose
/// signature is all zeros must be cleanly rejected by the core. Fixed
/// constant input, so logging its *outcome* leaks nothing sensitive.
const String _kSelfCheckManifestJson = '{"format_version":1,'
    '"region":"self-check",'
    '"created_at":"2026-01-01T00:00:00Z",'
    '"mirrors":["https://self-check.invalid"],'
    '"entries":[]}';
const String _kSelfCheckSignatureHex = '00000000000000000000000000000000'
    '0000000000000000000000000000000000'
    '0000000000000000000000000000000000'
    '0000000000000000000000000000000000';

/// Loads the Rust library once and verifies signed pack manifests through
/// it.
class RustManifestSignatureVerifier implements ManifestSignatureVerifier {
  RustManifestSignatureVerifier._(this.coreVersion);

  /// Constructs a verifier over an already-initialized bridge (tests only;
  /// production code uses [load]).
  @visibleForTesting
  RustManifestSignatureVerifier.forTests(this.coreVersion);

  /// The version string reported by the loaded core (startup log only).
  final String coreVersion;

  static Future<RustManifestSignatureVerifier?>? _pending;

  /// Loads the native library, enables the developer mirror relaxation
  /// when this build was made with the dev dart-define, and returns a
  /// ready verifier — or `null` when the core cannot be loaded, so callers
  /// fail closed (downloads refused) instead of crashing.
  ///
  /// In debug builds this also runs a one-shot self-check: an all-zero
  /// signature over a fixed manifest must come back "not verified".
  static Future<RustManifestSignatureVerifier?> load() {
    return _pending ??= _load();
  }

  static Future<RustManifestSignatureVerifier?> _load() async {
    try {
      // The host integration test initializes the bridge first with a
      // loader pointed at the locally built library; reuse that.
      if (!bridge.RustLib.instance.initialized) {
        await bridge.RustLib.init();
      }
      final version = await bridge.coreVersion();
      if (kDevHttpMirrors) {
        await bridge.setDevHttpMirrorsAllowed(allowed: true);
      }
      if (kDebugMode) {
        // Prove the bridge round-trips and fails cleanly: an obviously
        // invalid signature must yield "not verified", not a crash.
        final outcome = await bridge.verifySignedManifest(
          manifestJson: _kSelfCheckManifestJson,
          signatureHex: _kSelfCheckSignatureHex,
        );
        debugPrint('OpenTrail core v$version loaded; '
            'signature self-check rejected=${!outcome.ok}');
      } else {
        debugPrint('OpenTrail core v$version loaded');
      }
      return RustManifestSignatureVerifier._(version);
    } catch (e) {
      // Fail closed: without the core, no manifest can be verified.
      debugPrint('OpenTrail core failed to load: $e');
      return null;
    }
  }

  @override
  Future<ManifestSignatureResult> verify(SignedPackManifest signed) async {
    try {
      final outcome = await bridge.verifySignedManifest(
        manifestJson: signed.manifestJson,
        signatureHex: signed.signature,
      );
      if (outcome.ok) {
        return ManifestSignatureResult.valid;
      }
      throw ManifestSignatureException(
          'manifest signature rejected by the Rust core');
    } on ManifestSignatureException {
      rethrow;
    } catch (_) {
      // Bridge error of any kind (malformed manifest, FFI failure, missing
      // library): fail closed, never treat as verified.
      throw ManifestSignatureException(
          'manifest signature could not be verified');
    }
  }
}
