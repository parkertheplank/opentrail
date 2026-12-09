/// Tracks installed packs on disk and detects files that were modified or
/// deleted since install.
///
/// State lives in a small JSON index next to the pack files. The index is
/// written atomically (temp file + rename) under a lock, so a crash mid-
/// write can never corrupt it, and concurrent writers cannot interleave
/// their read-modify-write cycles. A corrupt legacy index is renamed aside
/// and replaced by an empty one rather than breaking every pack record.
///
/// Integrity is checked against the SHA-256 and size recorded **at install
/// time from the signed manifest** ([InstalledPack.sha256], written once by
/// [PackStore.recordInstall] when the pack was downloaded through
/// [PackService.downloadPack]). The index is as writable as the pack file
/// itself, so tampering is detected against that manifest-derived record,
/// not against freshly computed values — a tampered file or a tampered
/// record makes the pair disagree, which is exactly what we can detect.
library;

import 'dart:convert';
import 'dart:io';

import '../support/async_mutex.dart';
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

  /// Size in bytes recorded at install time (from the signed manifest).
  final int size;

  /// SHA-256 recorded at install time (lowercase hex, from the signed
  /// manifest).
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

/// A cached hash result for one pack file, keyed by the file's size and
/// modification time so consecutive `isPackReady` calls (e.g. from map
/// frames) do not re-hash a large file every time.
class _HashCheckCacheEntry {
  const _HashCheckCacheEntry(this.size, this.modifiedMs, this.ok);

  final int size;
  final int modifiedMs;
  final bool ok;
}

/// Stores installed packs in [directory] with a JSON index.
class PackStore {
  PackStore({required this.directory});

  /// Directory holding pack files and `packs.json`.
  final Directory directory;

  /// Serialises index writes (and the reads feeding them) so concurrent
  /// `recordInstall` calls cannot interleave their read-modify-write.
  final AsyncMutex _indexLock = AsyncMutex();

  /// Cache for hash checks, keyed by pack id.
  final Map<String, _HashCheckCacheEntry> _hashCache = {};

  File get _indexFile =>
      File('${directory.path}${Platform.pathSeparator}packs.json');

  /// Reads all install records.
  Future<List<InstalledPack>> installedPacks() => _indexLock.run(_loadUnlocked);

  /// Lock-free read used by the write path (which already holds the lock).
  Future<List<InstalledPack>> _loadUnlocked() async {
    if (!await _indexFile.exists()) return const [];
    String text;
    try {
      text = await _indexFile.readAsString();
    } on FileSystemException catch (e) {
      throw PackStoreException('cannot read pack index: ${e.message}');
    }
    try {
      final decoded = jsonDecode(text);
      if (decoded is! Map<String, Object?>) {
        throw const FormatException('pack index is not a JSON object');
      }
      final list = decoded['packs'] as List<Object?>? ?? const [];
      return [
        for (final entry in list)
          InstalledPack.fromJson(entry! as Map<String, Object?>),
      ];
    } on FormatException {
      await _renameCorruptIndexAside();
      return const [];
    } on TypeError {
      await _renameCorruptIndexAside();
      return const [];
    }
  }

  /// A corrupt index must never take every installed pack record down with
  /// it: rename it aside for inspection and start an empty one.
  Future<void> _renameCorruptIndexAside() async {
    try {
      if (await _indexFile.exists()) {
        final stamp = DateTime.now().toUtc().millisecondsSinceEpoch;
        await _indexFile.rename('${_indexFile.path}.corrupt-$stamp');
      }
    } on FileSystemException {
      // Best effort; the empty index below is written over it anyway.
    }
  }

  /// Atomic index write: encode to a temp file, fsync-ish flush, then
  /// rename over the index, so a crash mid-write leaves the previous index
  /// (or the temp file) — never a torn `packs.json`.
  Future<void> _writeIndexUnlocked(List<InstalledPack> packs) async {
    await directory.create(recursive: true);
    // The pack store is re-downloadable device-local data: keep it out of
    // iCloud backups (no-op on non-iOS platforms).
    await excludeFromIcloudBackup(directory.path);
    await excludeFromIcloudBackup(_indexFile.path);
    final tmp = File('${_indexFile.path}.tmp');
    await tmp.writeAsString(
      jsonEncode({
        'format_version': 1,
        'packs': [for (final p in packs) p.toJson()],
      }),
      flush: true,
    );
    await tmp.rename(_indexFile.path);
  }

  /// Records a verified pack file as installed.
  ///
  /// The caller must have verified [file] against the signed manifest
  /// before calling this; [size] and [sha256] must be the manifest entry's
  /// values, written once here and never recomputed from the file. The
  /// install timestamp is provided so tests can be deterministic;
  /// production callers pass the current time.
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
    await _indexLock.run(() async {
      final packs = [
        for (final p in await _loadUnlocked())
          if (p.id != id) p,
        InstalledPack(
          id: id,
          region: region,
          // Confine the recorded path to this store directory: only the
          // file name is meaningful, and a foreign path would let a
          // corrupt index point integrity checks at arbitrary files.
          path:
              '${directory.path}${Platform.pathSeparator}${_fileNameOf(file)}',
          size: size,
          sha256: sha256,
          installedAt:
              installedAtIso ?? DateTime.now().toUtc().toIso8601String(),
          builtAt: builtAt,
          kind: kind,
        ),
      ];
      _hashCache.remove(id);
      await _writeIndexUnlocked(packs);
    });
  }

  /// Removes the install record for [id] (does not delete the file).
  Future<void> forgetPack(String id) async {
    await _indexLock.run(() async {
      if (!await _indexFile.exists()) return;
      final packs = [
        for (final p in await _loadUnlocked())
          if (p.id != id) p,
      ];
      _hashCache.remove(id);
      await _writeIndexUnlocked(packs);
    });
  }

  /// The pack file's name, independent of the directory it came from.
  String _fileNameOf(File file) {
    final path = file.path;
    final separator = Platform.pathSeparator;
    final lastSlash = path.lastIndexOf(separator);
    return lastSlash >= 0 ? path.substring(lastSlash + 1) : path;
  }

  /// The pack file confined to this store directory: whatever path the
  /// (writable) index claims, we only ever hash files inside the store.
  File _confinedFile(InstalledPack pack) => File(
      '${directory.path}${Platform.pathSeparator}${_fileNameOf(File(pack.path))}');

  /// True when the pack's file exists on disk and its contents still match
  /// the SHA-256 recorded from the signed manifest at install time.
  ///
  /// This hashes the file, but caches the result per file size and
  /// modification time so polling it every map frame does not re-hash a
  /// large pack; any byte or size change invalidates the cache via mtime.
  Future<bool> isPackReady(String id) async {
    final pack = await _packById(id);
    if (pack == null) return false;
    return _matchesRecordedHash(pack);
  }

  Future<InstalledPack?> _packById(String id) async {
    for (final pack in await installedPacks()) {
      if (pack.id == id) return pack;
    }
    return null;
  }

  /// Full integrity check of every installed pack (hashes each file,
  /// against the manifest-derived install record).
  Future<List<PackIntegrityReport>> checkIntegrity() async {
    final reports = <PackIntegrityReport>[];
    for (final pack in await installedPacks()) {
      final file = _confinedFile(pack);
      if (!await file.exists()) {
        reports
            .add(PackIntegrityReport(pack: pack, state: PackIntegrity.missing));
        continue;
      }
      final hashOk = await _matchesRecordedHash(pack);
      reports.add(PackIntegrityReport(
        pack: pack,
        state: hashOk ? PackIntegrity.ok : PackIntegrity.modified,
      ));
    }
    return reports;
  }

  /// Whether the file's size and SHA-256 still match the install record
  /// (which was taken from the signed manifest at install time).
  Future<bool> _matchesRecordedHash(InstalledPack pack) async {
    final file = _confinedFile(pack);
    FileStat stat;
    try {
      stat = await file.stat();
    } on FileSystemException {
      return false;
    }
    if (stat.type != FileSystemEntityType.file) return false;
    final key = pack.id;
    final cached = _hashCache[key];
    if (cached != null &&
        cached.size == stat.size &&
        cached.modifiedMs == stat.modified.millisecondsSinceEpoch) {
      return cached.ok;
    }
    bool ok;
    try {
      if (stat.size != pack.size) {
        ok = false;
      } else {
        ok = constantTimeHexEquals(await sha256OfFile(file), pack.sha256);
      }
    } on PackVerificationException {
      ok = false;
    }
    _hashCache[key] = _HashCheckCacheEntry(
      stat.size,
      stat.modified.millisecondsSinceEpoch,
      ok,
    );
    return ok;
  }
}
