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
    return PackEntry(
      id: json['id'] as String,
      region: json['region'] as String,
      kind: json['kind'] as String,
      filename: json['filename'] as String,
      sizeBytes: (json['size_bytes'] as num).toInt(),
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

/// A manifest together with its Ed25519 signature and public key (hex)
/// (`SignedPackManifest` in Rust). Parsing only — verification is performed
/// by [ManifestSignatureVerifier] in the Rust core.
class SignedPackManifest {
  const SignedPackManifest({
    required this.manifest,
    required this.publicKey,
    required this.signature,
  });

  final PackManifest manifest;

  /// Verifying key, 32 bytes hex.
  final String publicKey;

  /// Ed25519 signature over the canonical manifest payload, 64 bytes hex.
  final String signature;

  factory SignedPackManifest.fromJson(Map<String, Object?> json) {
    return SignedPackManifest(
      manifest:
          PackManifest.fromJson(json['manifest']! as Map<String, Object?>),
      publicKey: json['public_key'] as String,
      signature: json['signature'] as String,
    );
  }

  static SignedPackManifest parse(String text) =>
      SignedPackManifest.fromJson(jsonDecode(text) as Map<String, Object?>);
}
