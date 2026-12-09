/// Signed pack manifest model (`core/opentrail-core/src/manifest.rs` contract).
///
/// Regional data packs (vector base, DEM, public lands, trail graphs,
/// catalogs) are distributed as single files from static mirrors. Integrity
/// is guaranteed by a `manifest.json` signed with Ed25519, containing
/// per-file SHA-256 checksums and the mirror URL list.
///
/// Field names here mirror the Rust structs exactly, because the signed
/// payload is the canonical JSON serialization of the Rust structs and the
/// Ed25519 verification (performed in the Rust core via FFI, see
/// [ManifestSignatureVerifier]) must read the same bytes that were signed.
library;

import 'dart:convert';

/// Current manifest format version (`MANIFEST_FORMAT_VERSION` in Rust).
const int kManifestFormatVersion = 1;

/// One data pack file in a manifest (`PackEntry` in Rust).
class PackEntry {
  const PackEntry({
    required this.id,
    required this.region,
    required this.kind,
    required this.filename,
    required this.sizeBytes,
    required this.sha256,
    required this.builtAt,
    required this.mirrors,
  });

  /// Stable pack identifier (e.g. `dc-base`).
  final String id;

  /// Region identifier the pack belongs to (e.g. `us-district-of-columbia`).
  final String region;

  /// Pack kind (e.g. `pmtiles`, `otg`, `sqlite`).
  final String kind;

  /// File name within the pack directory.
  final String filename;

  /// File size in bytes.
  final int sizeBytes;

  /// SHA-256 of the file contents, lowercase hex.
  final String sha256;

  /// RFC 3339 build timestamp of the underlying data.
  final String builtAt;

  /// Mirror base URLs that serve this pack.
  final List<String> mirrors;

  factory PackEntry.fromJson(Map<String, Object?> json) {
    final sizeBytes = (json['size_bytes'] as num).toInt();
    if (sizeBytes <= 0) {
      // `size_bytes = 0` would disable the streaming size cap and let a
      // mirror stream unbounded data to disk; reject it outright.
      throw FormatException(
          'pack entry "${json['id']}" declares no positive size_bytes '
          '($sizeBytes)');
    }
    return PackEntry(
      id: json['id'] as String,
      region: json['region'] as String,
      kind: json['kind'] as String,
      filename: json['filename'] as String,
      sizeBytes: sizeBytes,
      sha256: json['sha256'] as String,
      builtAt: json['built_at'] as String,
      mirrors: [
        for (final m in (json['mirrors'] as List<Object?>?) ?? const [])
          m as String,
      ],
    );
  }

  /// URL for [filename] on a given mirror base URL.
  Uri urlOnMirror(String mirrorBaseUrl) {
    final base = mirrorBaseUrl.endsWith('/')
        ? mirrorBaseUrl.substring(0, mirrorBaseUrl.length - 1)
        : mirrorBaseUrl;
    return Uri.parse('$base/$region/$kind/$filename');
  }
}

/// The unsigned manifest document (`PackManifest` in Rust).
class PackManifest {
  const PackManifest({
    required this.formatVersion,
    required this.region,
    required this.createdAt,
    required this.entries,
    required this.mirrors,
  });

  final int formatVersion;
  final String region;

  /// RFC 3339 creation timestamp of this manifest.
  final String createdAt;
  final List<PackEntry> entries;

  /// Mirror base URLs serving every pack in this region.
  final List<String> mirrors;

  factory PackManifest.fromJson(Map<String, Object?> json) {
    final version = (json['format_version'] as num?)?.toInt();
    if (version != kManifestFormatVersion) {
      // An unknown format version means field semantics may differ from
      // what this app was built against; refuse the whole document.
      throw FormatException('unsupported manifest format_version: $version '
          '(this app supports $kManifestFormatVersion)');
    }
    return PackManifest(
      formatVersion: (json['format_version'] as num).toInt(),
      region: json['region'] as String,
      createdAt: json['created_at'] as String,
      entries: [
        for (final e in (json['entries'] as List<Object?>?) ?? const [])
          PackEntry.fromJson(e! as Map<String, Object?>),
      ],
      mirrors: [
        for (final m in (json['mirrors'] as List<Object?>?) ?? const [])
          m as String,
      ],
    );
  }

  /// Parses a manifest document from JSON text.
  static PackManifest parse(String text) =>
      PackManifest.fromJson(jsonDecode(text) as Map<String, Object?>);

  PackEntry? entryById(String id) {
    for (final entry in entries) {
      if (entry.id == id) return entry;
    }
    return null;
  }
}

/// A manifest together with its Ed25519 signature (`SignedPackManifest` in
/// Rust). Parsing only — verification is performed by
/// [ManifestSignatureVerifier] in the Rust core.
///
/// **The verifying key is never taken from the document.** OpenTrail's
/// release verifying key is pinned inside the Rust core
/// (`opentrail-core`), which compiled it in at build time. A manifest (or
/// any other network document) that carries a `public_key` field must not
/// be able to pick the key its own signature is checked against, so this
/// class deliberately does not expose one; any `public_key` present in the
/// fetched JSON is ignored.
class SignedPackManifest {
  const SignedPackManifest({
    required this.manifest,
    required this.manifestJson,
    required this.signature,
  });

  final PackManifest manifest;

  /// The manifest payload text the Rust core verifies the signature over.
  ///
  /// The Ed25519 signature covers the exact JSON bytes the pipeline's Rust
  /// `sign-manifest` command serialized, so the FFI verifier must be called
  /// with precisely this text — not with a re-serialization of the parsed
  /// [manifest] model. [fromJson] therefore re-encodes the `manifest`
  /// member compactly and in document order, which reproduces the
  /// canonical serde serialization byte for byte (no whitespace, struct
  /// field order, integers without decimal points).
  final String manifestJson;

  /// Ed25519 signature over [manifestJson], 64 bytes hex.
  final String signature;

  factory SignedPackManifest.fromJson(Map<String, Object?> json) {
    return SignedPackManifest(
      manifest:
          PackManifest.fromJson(json['manifest']! as Map<String, Object?>),
      manifestJson: jsonEncode(json['manifest']),
      signature: json['signature'] as String,
    );
  }

  static SignedPackManifest parse(String text) =>
      SignedPackManifest.fromJson(jsonDecode(text) as Map<String, Object?>);
}
