/// High-level pack workflow: fetch the signed manifest, verify its
/// signature, download and verify the pack file, then record it as
/// installed.
///
/// The manifest signature gate is non-negotiable: if no
/// [ManifestSignatureVerifier] has been injected (the Rust-core FFI
/// verifier failed to load), [PackService.fetchSignedManifest] throws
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
import 'rust_manifest_signature_verifier.dart' show kDevHttpMirrors;

/// Enforces the mirror scheme gate: every mirror must be `https` — except
/// when this build was made with the developer dart-define for local pack
/// hosting, which additionally allows plain `http` on private-network
/// hosts. Signature and checksum verification stay mandatory either way,
/// and the signed manifest itself must still verify first (the Rust core
/// applies the same private-host rule).
///
/// Throws [PackDownloadException] when a mirror violates the gate.
void enforceMirrorSchemeGate(
  Iterable<String> mirrors, {
  required bool allowDevHttpMirrors,
  required String filename,
}) {
  for (final mirror in mirrors) {
    final url = Uri.tryParse(mirror);
    final scheme = url?.scheme;
    if (scheme == 'https') continue;
    if (allowDevHttpMirrors && url != null && isPrivateNetworkHttpMirror(url)) {
      continue;
    }
    throw PackDownloadException(
        'mirror for "$filename" must use https: "$mirror"');
  }
}

/// Maximum manifest document size read into memory (a few MB is generous
/// for a JSON index of regional packs; a larger "manifest" is an attack).
const int kMaxManifestBytes = 4 * 1024 * 1024;

/// Whether `url` is an `http://` URL pointing at a private-network host:
/// loopback (including `10.0.2.2`, the Android emulator's host alias) or an
/// RFC 1918 address. Only literal hosts are checked — a name resolving to a
/// private address is not special-cased, so the developer flag cannot be
/// widened by DNS tricks.
///
/// Used only when the build sets `--dart-define=OPENTRAIL_DEV_HTTP_MIRRORS=true`
/// for local pack hosting; see `app/flutter/README.md`.
bool isPrivateNetworkHttpMirror(Uri url) {
  if (url.scheme != 'http') return false;
  final host = url.host;
  if (host.isEmpty) return false;
  if (host == 'localhost' || host == '::1' || host == '[::1]') return true;
  final parts = host.split('.');
  if (parts.length != 4) return false;
  final octets = [for (final part in parts) int.tryParse(part)];
  if (octets.any((o) => o == null || o < 0 || o > 255)) return false;
  final a = octets[0]!;
  final b = octets[1]!;
  // Loopback 127.0.0.0/8 and RFC 1918: 10/8, 172.16/12, 192.168/16.
  if (a == 127 || a == 10) return true;
  if (a == 192 && b == 168) return true;
  if (a == 172 && b >= 16 && b <= 31) return true;
  return false;
}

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
    this.allowDevHttpMirrors = kDevHttpMirrors,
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

  /// The build-time developer flag for local pack hosting
  /// (`OPENTRAIL_DEV_HTTP_MIRRORS`, see `app/flutter/README.md`). When
  /// true, plain `http` mirrors on private-network hosts are allowed in
  /// addition to https. Defaults to the compiled dart-define so production
  /// builds keep strict https; tests inject the value directly.
  final bool allowDevHttpMirrors;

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
          'The Ed25519 check runs in the Rust core and is loaded through '
          'FFI at startup; a null verifier means it failed to load.');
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
    if (requireHttpsMirrors) {
      enforceMirrorSchemeGate(
        entry.mirrors,
        allowDevHttpMirrors: allowDevHttpMirrors,
        filename: entry.filename,
      );
    }
    final mirrors = entry.mirrors;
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
