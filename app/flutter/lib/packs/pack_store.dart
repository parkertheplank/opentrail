/// Tracks installed packs on disk and detects files that were modified or
/// deleted since install.
///
/// State lives in a small JSON index next to the pack files; the pack file
/// itself is the source of truth for integrity (the index never claims a
/// pack is ready without re-checking size and SHA-256 when asked to be
/// certain — see [PackStore.checkIntegrity]).
library;

import 'dart:convert';
import 'dart:io';

import '../support/backup_exclusion.dart';
import 'pack_verifier.dart';

/// An installed pack record.
class InstalledPack {
  const InstalledPack({
    required this.id,
    required this.region,
    required this.path,
    required this.size,
    required this.sha256,
    required this.installedAt,
    this.builtAt = '',
    required this.kind,
  });

  /// Stable pack identifier from the manifest.
  final String id;

  /// Region identifier from the manifest (e.g. `us-district-of-columbia`).
  final String region;

  /// Absolute path of the installed pack file.
  final String path;

  /// Size in bytes recorded at install time.
  final int size;

  /// SHA-256 recorded at install time (lowercase hex).
  final String sha256;

  /// RFC 3339 install timestamp.
  final String installedAt;

  /// RFC 3339 build timestamp of the underlying data, from the manifest.
  final String builtAt;

  /// Pack kind (`pmtiles`, `otg`, `sqlite`, ...).
  final String kind;

  Map<String, Object?> toJson() => {
        'id': id,
        'region': region,
        'path': path,
        'size': size,
        'sha256': sha256,
        'installed_at': installedAt,
        'built_at': builtAt,
        'kind': kind,
      };

  static InstalledPack fromJson(Map<String, Object?> json) => InstalledPack(
        id: json['id'] as String,
        region: json['region'] as String,
        path: json['path'] as String,
        size: (json['size'] as num).toInt(),
        sha256: json['sha256'] as String,
        installedAt: json['installed_at'] as String,
        builtAt: (json['built_at'] as String?) ?? '',
        kind: json['kind'] as String,
      );
}

/// Integrity state of an installed pack.
enum PackIntegrity {
  /// File present, size and SHA-256 match the install record.
  ok,

  /// File is gone.
  missing,

  /// File present but size or SHA-256 differ from the install record.
  modified,
}

/// Result of [PackStore.checkIntegrity].
class PackIntegrityReport {
  const PackIntegrityReport({required this.pack, required this.state});

  final InstalledPack pack;
  final PackIntegrity state;
}

/// Errors raised by the store.
class PackStoreException implements Exception {
  PackStoreException(this.message);

  final String message;

  @override
  String toString() => 'PackStoreException: $message';
}

/// Stores installed packs in [directory] with a JSON index.
class PackStore {
  PackStore({required this.directory});

  /// Directory holding pack files and `packs.json`.
  final Directory directory;

  File get _indexFile =>
      File('${directory.path}${Platform.pathSeparator}packs.json');

  /// Reads all install records.
  Future<List<InstalledPack>> installedPacks() async {
    if (!await _indexFile.exists()) return const [];
    String text;
    try {
      text = await _indexFile.readAsString();
    } on FileSystemException catch (e) {
      throw PackStoreException('cannot read pack index: ${e.message}');
    }
    final decoded = jsonDecode(text) as Map<String, Object?>;
    final list = decoded['packs'] as List<Object?>? ?? const [];
    return [
      for (final entry in list)
        InstalledPack.fromJson(entry! as Map<String, Object?>),
    ];
  }

  /// Records a verified pack file as installed.
  ///
  /// The caller must have verified [file] against the signed manifest
  /// before calling this. The install timestamp is provided so tests can be
  /// deterministic; production callers pass the current time.
  Future<void> recordInstall({
    required String id,
    required String region,
    required File file,
    required int size,
    required String sha256,
    required String kind,
    String builtAt = '',
    String? installedAtIso,
  }) async {
    final packs = [
      for (final p in await installedPacks())
        if (p.id != id) p,
      InstalledPack(
        id: id,
        region: region,
        path: file.path,
        size: size,
        sha256: sha256,
        installedAt: installedAtIso ?? DateTime.now().toUtc().toIso8601String(),
        builtAt: builtAt,
        kind: kind,
      ),
    ];
    await directory.create(recursive: true);
    // The pack store is re-downloadable device-local data: keep it out of
    // iCloud backups (no-op on non-iOS platforms).
    await excludeFromIcloudBackup(directory.path);
    await excludeFromIcloudBackup(_indexFile.path);
    await _indexFile.writeAsString(jsonEncode({
      'format_version': 1,
      'packs': [for (final p in packs) p.toJson()],
    }));
  }

  /// Removes the install record for [id] (does not delete the file).
  Future<void> forgetPack(String id) async {
    final packs = [
      for (final p in await installedPacks())
        if (p.id != id) p,
    ];
    if (!await _indexFile.exists()) return;
    await _indexFile.writeAsString(jsonEncode({
      'format_version': 1,
      'packs': [for (final p in packs) p.toJson()],
    }));
  }

  /// True when the pack exists on disk and at least its size still matches.
  ///
  /// Cheap, no hashing. [checkIntegrity] does the full SHA-256 comparison.
  Future<bool> isPackReady(String id) async {
    final packs = await installedPacks();
    for (final pack in packs) {
      if (pack.id != id) continue;
      final file = File(pack.path);
      if (!await file.exists()) return false;
      return await file.length() == pack.size;
    }
    return false;
  }

  /// Full integrity check of every installed pack (hashes each file).
  Future<List<PackIntegrityReport>> checkIntegrity() async {
    final reports = <PackIntegrityReport>[];
    for (final pack in await installedPacks()) {
      final file = File(pack.path);
      if (!await file.exists()) {
        reports
            .add(PackIntegrityReport(pack: pack, state: PackIntegrity.missing));
        continue;
      }
      final sizeOk = await file.length() == pack.size;
      final hashOk = await sha256OfFile(file) == pack.sha256;
      reports.add(PackIntegrityReport(
        pack: pack,
        state: sizeOk && hashOk ? PackIntegrity.ok : PackIntegrity.modified,
      ));
    }
    return reports;
  }
}
