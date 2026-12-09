/// High-level pack workflow: fetch the signed manifest, verify its
/// signature, download and verify the pack file, then record it as
/// installed.
///
/// The manifest signature gate is non-negotiable: if no
/// [ManifestSignatureVerifier] has been injected (the FFI binding to the
/// Rust core is not built yet), [PackService.fetchSignedManifest] throws
/// [SignatureVerifierMissing] and the download flow never starts.
/// Downloading unsigned data into a pack store that drives offline
/// navigation would be worse than having no packs at all.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'manifest_signature_verifier.dart';
import 'pack_downloader.dart';
import 'pack_manifest.dart';
import 'pack_store.dart';

/// Maximum manifest document size read into memory (a few MB is generous
/// for a JSON index of regional packs; a larger "manifest" is an attack).
const int kMaxManifestBytes = 4 * 1024 * 1024;

/// Thrown when the pack flow is asked to run without a manifest signature
/// verifier. This is the "refuse to start" behavior the security model
/// requires; it must not be caught and downgraded to a skipped check.
class SignatureVerifierMissing implements Exception {
  SignatureVerifierMissing(this.message);

  final String message;

  @override
  String toString() => 'SignatureVerifierMissing: $message';
}

/// A manifest that passed Ed25519 verification against the key pinned in
/// the Rust core.
///
/// This type has a private constructor and is only constructable inside
/// this library — that is, only by [PackService.fetchSignedManifest] after
/// [ManifestSignatureVerifier] accepted the signature. Pack download APIs
/// take [VerifiedPackEntry] instead of plain [PackEntry], so application
/// code cannot feed entries from an arbitrary, unsigned document into the
/// download flow.
class VerifiedPackManifest {
  const VerifiedPackManifest._(this.manifest, this.entries);

  /// The verified manifest document.
  final PackManifest manifest;

  /// The manifest's entries, each marked as coming from this verified
  /// manifest.
  final List<VerifiedPackEntry> entries;
}

/// One entry of a verified manifest; see [VerifiedPackManifest].
class VerifiedPackEntry {
  const VerifiedPackEntry._(this.entry);

  /// The verified entry.
  final PackEntry entry;

  /// URL for the entry's file on a given mirror base URL.
  Uri urlOnMirror(String mirrorBaseUrl) => entry.urlOnMirror(mirrorBaseUrl);
}

/// Fetches, verifies, and installs packs.
class PackService {
  PackService({
    required this.packStore,
    required this.destinationDirectory,
    this.signatureVerifier,
    PackDownloader? downloader,
    this.requireHttpsMirrors = true,
  }) : _downloader = downloader ?? PackDownloader();

  final PackStore packStore;

  /// Directory where pack files are downloaded and stored.
  final Directory destinationDirectory;

  /// The injected manifest signature verifier. Null until the Rust core
  /// FFI binding is wired in — and null means downloads are refused.
  final ManifestSignatureVerifier? signatureVerifier;

  final PackDownloader _downloader;

  /// Whether every mirror must use https. Production keeps the default
  /// (true): the mirror list comes from a replayable manifest, and an http
  /// mirror would let a network attacker substitute pack bytes wholesale.
  /// Tests that serve packs from a loopback http server set this false.
  final bool requireHttpsMirrors;

  /// In-flight downloads by filename. A second request for the same pack
  /// joins the running download instead of racing it to the same `.part`
  /// file (two writers to one temp file corrupt each other).
  final Map<String, Future<File>> _inFlight = {};

  /// Fetches a signed manifest from [manifestUrl] and verifies its Ed25519
  /// signature against the key pinned in the Rust core.
  ///
  /// Throws [SignatureVerifierMissing] when no verifier has been injected;
  /// [ManifestSignatureException] when the signature is invalid.
  Future<VerifiedPackManifest> fetchSignedManifest(Uri manifestUrl) async {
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
      final response = await request.close().timeout(
            const Duration(seconds: 30),
            onTimeout: () => throw PackDownloadException(
                'manifest fetch did not respond within 30s'),
          );
      if (response.statusCode != 200) {
        throw PackDownloadException(
            'manifest fetch returned ${response.statusCode}');
      }
      // Cap the document read into memory: a manifest is a few KB of JSON
      // at most, and anything larger is not a manifest but an attack.
      final body = BytesBuilder(copy: false);
      await for (final chunk in response) {
        body.add(chunk);
        if (body.length > kMaxManifestBytes) {
          throw PackDownloadException(
              'manifest larger than $kMaxManifestBytes bytes; refusing it');
        }
      }
      final signed = SignedPackManifest.parse(utf8.decode(body.takeBytes()));
      final result = await verifier.verify(signed);
      if (result != ManifestSignatureResult.valid) {
        throw ManifestSignatureException('manifest signature invalid');
      }
      return VerifiedPackManifest._(
        signed.manifest,
        [
          for (final entry in signed.manifest.entries)
            VerifiedPackEntry._(entry),
        ],
      );
    } finally {
      client.close(force: true);
    }
  }

  /// Downloads and installs one entry from an already-verified manifest.
  ///
  /// [entry] must come from [fetchSignedManifest]: the type
  /// [VerifiedPackEntry] is only constructable there, so an arbitrary
  /// unsigned manifest entry cannot reach the download flow.
  ///
  /// Concurrent calls for the same file are serialised: the second call
  /// joins the first instead of racing it (per-filename lock).
  Future<File> downloadPack({
    required VerifiedPackEntry verified,
    PackDownloadCancel? cancel,
    void Function(PackDownloadProgress progress)? onProgress,
  }) async {
    final entry = verified.entry;
    final pending = _inFlight[entry.filename];
    if (pending != null) {
      // Join the running download for the same pack file.
      return pending;
    }
    final download = _downloadAndRecord(verified, cancel, onProgress);
    // Store the wrapped future so joiners observe the same completion as
    // the first caller.
    late final Future<File> joined;
    joined = download.whenComplete(() {
      if (identical(_inFlight[entry.filename], joined)) {
        _inFlight.remove(entry.filename);
      }
    });
    _inFlight[entry.filename] = joined;
    return joined;
  }

  Future<File> _downloadAndRecord(
    VerifiedPackEntry verified,
    PackDownloadCancel? cancel,
    void Function(PackDownloadProgress progress)? onProgress,
  ) async {
    final entry = verified.entry;
    // Every mirror must be https (see [requireHttpsMirrors]).
    final mirrors = entry.mirrors;
    if (requireHttpsMirrors) {
      for (final mirror in mirrors) {
        final scheme = Uri.tryParse(mirror)?.scheme;
        if (scheme != 'https') {
          throw PackDownloadException(
              'mirror for "${entry.filename}" must use https: "$mirror"');
        }
      }
    }
    final file = await _downloader.download(
      urlFor: (mirrorBase) => entry.urlOnMirror(mirrorBase),
      mirrorBaseUrls: mirrors,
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
