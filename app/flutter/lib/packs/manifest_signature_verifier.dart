/// Injected interface for verifying the Ed25519 signature over a pack
/// manifest.
///
/// **Security-critical: this check belongs to the Rust core.** Ed25519
/// verification of the signed manifest (`core/opentrail-core/src/manifest.rs`,
/// `verify_manifest`) is what makes a downloaded pack trustworthy in the
/// first place; every mirror serves the same manifest bytes, and only this
/// signature binds them to OpenTrail's release key.
///
/// **The release verifying key is pinned in the Rust core.** It is compiled
/// into `opentrail-core` at build time and this interface neither accepts
/// nor exposes a public key: [SignedPackManifest] carries only the
/// signature, and any `public_key` field in a fetched document is ignored
/// by the Dart side. A manifest can therefore never choose the key its own
/// signature is verified against.
///
/// The Dart FFI binding to `opentrail-core` lands in a later round (it needs
/// the Android NDK to build the native library). Until a real verifier is
/// injected, the download flow **refuses to start** rather than skipping
/// verification: a placeholder that silently returned "verified" would let
/// an attacker swap a malicious manifest.
library;

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'pack_manifest.dart';

/// Result of verifying a signed manifest.
enum ManifestSignatureResult {
  /// Signature verifies against OpenTrail's release key.
  valid,

  /// The signature does not verify (tampered manifest or wrong key).
  invalid,
}

/// Errors raised while verifying a signed manifest.
class ManifestSignatureException implements Exception {
  ManifestSignatureException(this.message);

  final String message;

  @override
  String toString() => 'ManifestSignatureException: $message';
}

/// Verifies the Ed25519 signature over a [SignedPackManifest].
///
/// Exactly one production implementation is planned: the FFI-backed
/// `RustManifestSignatureVerifier`, which calls
/// `ffi_api::verify_signed_manifest(signed.manifestJson, signed.signature)`
/// — exactly the two values [SignedPackManifest] carries, no key — against
/// the release verifying key compiled into `opentrail-core`. It is not
/// implementable in Dart and must not be faked.
abstract interface class ManifestSignatureVerifier {
  /// Verifies the manifest signature.
  ///
  /// Returns [ManifestSignatureResult.valid] when the signature verifies;
  /// throws [ManifestSignatureException] when the manifest is malformed or
  /// the signature is invalid, so callers cannot accidentally treat an
  /// unverified manifest as trusted.
  Future<ManifestSignatureResult> verify(SignedPackManifest signed);
}

/// A verifier that accepts or rejects every manifest.
///
/// **For tests only.** Never inject this outside a test: the download flow
/// treats an injected verifier as the gatekeeper for pack authenticity.
/// It rejects by default, so constructing one without `acceptAll: true`
/// cannot accidentally turn verification off.
@visibleForTesting
class ManifestSignatureVerifierForTests implements ManifestSignatureVerifier {
  ManifestSignatureVerifierForTests({this.acceptAll = false});

  /// When true, verification always succeeds; otherwise it always fails
  /// (used to test rejection paths).
  final bool acceptAll;

  @override
  Future<ManifestSignatureResult> verify(SignedPackManifest signed) async {
    if (!acceptAll) {
      throw ManifestSignatureException('signature does not verify (fake)');
    }
    return ManifestSignatureResult.valid;
  }
}
