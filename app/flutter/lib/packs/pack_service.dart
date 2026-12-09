/// High-level pack workflow: fetch the signed manifest, verify its
/// signature, download and verify the pack file, then record it as
/// installed.
///
/// The manifest signature gate is non-negotiable: if no
/// [ManifestSignatureVerifier] has been injected (the FFI binding to the
/// Rust core is not built yet), [PackService.fetchSignedManifest] throws
/// [SignatureVerifierMissing] and [PackService.downloadPack] refuses to
/// start. Downloading unsigned data into a pack store that drives offline
/// navigation would be worse than having no packs at all.
library;

import 'dart:convert';
import 'dart:io';

import 'manifest_signature_verifier.dart';
import 'pack_downloader.dart';
import 'pack_manifest.dart';
import 'pack_store.dart';

/// Thrown when the pack flow is asked to run without a manifest signature
/// verifier. This is the "refuse to start" behavior the security model
/// requires; it must not be caught and downgraded to a skipped check.
class SignatureVerifierMissing implements Exception {
  SignatureVerifierMissing(this.message);

  final String message;

  @override
  String toString() => 'SignatureVerifierMissing: $message';
}

/// Fetches, verifies, and installs packs.
class PackService {
  PackService({
    required this.packStore,
    required this.destinationDirectory,
    this.signatureVerifier,
    PackDownloader? downloader,
  }) : _downloader = downloader ?? PackDownloader();

  final PackStore packStore;

  /// Directory where pack files are downloaded and stored.
  final Directory destinationDirectory;

  /// The injected manifest signature verifier. Null until the Rust core
  /// FFI binding is wired in — and null means downloads are refused.
  final ManifestSignatureVerifier? signatureVerifier;

  final PackDownloader _downloader;

  /// Fetches a signed manifest from [manifestUrl] and verifies its Ed25519
  /// signature.
  ///
  /// Throws [SignatureVerifierMissing] when no verifier has been injected;
  /// [ManifestSignatureException] when the signature is invalid.
  Future<PackManifest> fetchSignedManifest(Uri manifestUrl) async {
    final verifier = signatureVerifier;
    if (verifier == null) {
      throw SignatureVerifierMissing(
          'no manifest signature verifier injected; refusing to fetch packs. '
          'The Ed25519 check runs in the Rust core and is wired through FFI '
          'in a later round.');
    }
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      final request = await client.getUrl(manifestUrl);
      final response = await request.close();
      if (response.statusCode != 200) {
        throw PackDownloadException(
            'manifest fetch returned ${response.statusCode}');
      }
      final body = await response.transform(utf8.decoder).join();
      final signed = SignedPackManifest.parse(body);
      final result = await verifier.verify(signed);
      if (result != ManifestSignatureResult.valid) {
        throw ManifestSignatureException('manifest signature invalid');
      }
      return signed.manifest;
    } finally {
      client.close(force: true);
    }
  }

  /// Downloads and installs one pack entry from an already-verified
  /// manifest.
  ///
  /// The caller must have obtained [entry] from [fetchSignedManifest] (or
  /// equivalent verified channel). Returns the installed file.
  Future<File> downloadPack({
    required PackEntry entry,
    PackDownloadCancel? cancel,
    void Function(PackDownloadProgress progress)? onProgress,
  }) async {
    if (signatureVerifier == null) {
      throw SignatureVerifierMissing(
          'no manifest signature verifier injected; refusing to download '
          '"${entry.id}".');
    }
    final file = await _downloader.download(
      urlFor: (mirrorBase) => entry.urlOnMirror(mirrorBase),
      mirrorBaseUrls:
          entry.mirrors.isNotEmpty ? entry.mirrors : const <String>[],
      filename: entry.filename,
      totalBytes: entry.sizeBytes,
      sha256: entry.sha256,
      destinationDirectory: destinationDirectory,
      cancel: cancel,
      onProgress: onProgress,
    );
    await packStore.recordInstall(
      id: entry.id,
      region: entry.region,
      file: file,
      size: entry.sizeBytes,
      sha256: entry.sha256,
      kind: entry.kind,
      builtAt: entry.builtAt,
    );
    return file;
  }
}
