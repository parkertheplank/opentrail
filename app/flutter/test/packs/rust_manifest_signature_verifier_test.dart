/// Host integration test for the Rust-core manifest signature verifier.
///
/// Builds (or reuses) `rust_lib_opentrail` compiled for the host via
/// `cargo build -p rust_lib_opentrail` (see `test/rust_core_bridge_loader.dart`),
/// loads it with dart:ffi through flutter_rust_bridge, and exercises the
/// real `ffi_api::verify_signed_manifest` against the release key that is
/// compiled into the core.
///
/// **The private half of the pinned release key is not available to tests**
/// (it lives only on the signing machine), so the *accept* path cannot be
/// produced end to end here: it is covered by the Rust unit tests in
/// `core/opentrail-core/src/ffi_api.rs`, which pin a freshly generated
/// verifying key with the `release-key-test-seam` and verify a real
/// signature through the same function. What this test exercises end to end
/// is the *reject* path: a manifest signed with a different key, a garbage
/// signature, and a malformed document must all come back "not verified"
/// through the bridge, and the production [RustManifestSignatureVerifier]
/// must translate that into a [ManifestSignatureException] (fail closed).
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:ed25519_edwards/ed25519_edwards.dart' as ed;
import 'package:flutter_test/flutter_test.dart';

import 'package:opentrail/core_bridge/bridge.dart' as bridge;
import 'package:opentrail/packs/manifest_signature_verifier.dart';
import 'package:opentrail/packs/pack_manifest.dart';
import 'package:opentrail/packs/rust_manifest_signature_verifier.dart';
import '../rust_core_bridge_loader.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await initHostBridge();
  });

  /// Canonical manifest JSON in the Rust struct field order (the exact
  /// bytes serde serializes and the pipeline signs).
  String canonicalManifestJson() => jsonEncode(<String, Object?>{
        'format_version': 1,
        'region': 'us-test-region',
        'created_at': '2026-12-09T00:00:00Z',
        'entries': <Object?>[
          <String, Object?>{
            'id': 'test-base',
            'region': 'us-test-region',
            'kind': 'pmtiles',
            'filename': 'base.pmtiles',
            'size_bytes': 1234,
            'sha256': '0' * 64,
            'built_at': '2026-12-09T00:00:00Z',
            'mirrors': <Object?>['https://mirror.example/opentrail'],
          },
        ],
        'mirrors': <Object?>['https://mirror.example/opentrail'],
      });

  String toHex(List<int> bytes) =>
      bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  /// Signs [manifestJson] with a freshly generated key that is **not** the
  /// release key pinned in the core.
  String signWithDifferentKey(String manifestJson) {
    final keyPair = ed.generateKey();
    final signature = ed.sign(
        keyPair.privateKey, Uint8List.fromList(utf8.encode(manifestJson)));
    return toHex(signature);
  }

  test('a manifest signed with a different key is rejected', () async {
    final manifestJson = canonicalManifestJson();
    final wrongSignature = signWithDifferentKey(manifestJson);

    final outcome = await bridge.verifySignedManifest(
      manifestJson: manifestJson,
      signatureHex: wrongSignature,
    );
    expect(outcome.ok, isFalse,
        reason: 'a non-release key must not verify against the pinned key');
    expect(outcome.reason, isNotEmpty);
  });

  test('a garbage signature is rejected with a clean result', () async {
    final outcome = await bridge.verifySignedManifest(
      manifestJson: canonicalManifestJson(),
      signatureHex: '00' * 64,
    );
    expect(outcome.ok, isFalse);
    expect(outcome.reason, isNotEmpty);
  });

  test('a malformed manifest document is an error, not a crash', () async {
    expect(
      () => bridge.verifySignedManifest(
        manifestJson: 'not json at all',
        signatureHex: '00' * 64,
      ),
      throwsA(isA<Object>()),
    );
  });

  test('the production verifier fails closed on a rejected signature',
      () async {
    final verifier = RustManifestSignatureVerifier.forTests('0.1.0');
    final manifestJson = canonicalManifestJson();
    final signed = SignedPackManifest(
      manifest: PackManifest.parse(manifestJson),
      manifestJson: manifestJson,
      signature: signWithDifferentKey(manifestJson),
    );
    await expectLater(
      verifier.verify(signed),
      throwsA(isA<ManifestSignatureException>()),
    );
  });

  test('the production verifier fails closed on a bridge failure', () async {
    final verifier = RustManifestSignatureVerifier.forTests('0.1.0');
    final manifestJson = canonicalManifestJson();
    final signed = SignedPackManifest(
      manifest: PackManifest.parse(manifestJson),
      manifestJson: 'not json',
      signature: '00' * 64,
    );
    await expectLater(
      verifier.verify(signed),
      throwsA(isA<ManifestSignatureException>()),
    );
  });
}
