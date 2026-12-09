/// Saved routes storage.
///
/// The production destination is the SQLCipher vault from the Rust core
/// (§6.2), which arrives with the FFI binding in a later round. Until then,
/// [SavedRoutesRepository] has a temporary Dart implementation backed by a
/// JSON file in the app's documents directory.
///
/// **Documented limitation:** the temporary store is *unencrypted*. It must
/// never hold recorded GPS tracks (the user's own location history) or any
/// other sensitive data — only the route catalog ids and names the user
/// explicitly saved for offline use. The SQLCipher vault takes over the
/// whole file as soon as the core lands.
///
/// The file is written atomically (temp file + rename) under a lock, and a
/// corrupt file is renamed aside and replaced by an empty store, so the app
/// keeps working after a crash or a corrupted write.
library;

import 'dart:convert';
import 'dart:io';

import '../support/async_mutex.dart';
import '../support/backup_exclusion.dart';

/// One saved route reference.
///
/// Routes are keyed by their stable OpenStreetMap id ([osmId]); catalog-
/// internal row numbers change on every catalog rebuild and must never be
/// persisted.
class SavedRoute {
  const SavedRoute({
    required this.osmId,
    required this.name,
    required this.savedAt,
  });

  final int osmId;
  final String name;

  /// RFC 3339 timestamp when the route was saved.
  final String savedAt;

  Map<String, Object?> toJson() =>
      {'osm_id': osmId, 'name': name, 'saved_at': savedAt};

  static SavedRoute fromJson(Map<String, Object?> json) => SavedRoute(
        osmId: (json['osm_id'] as num).toInt(),
        name: json['name'] as String,
        savedAt: json['saved_at'] as String,
      );
}

/// Persists saved routes.
abstract interface class SavedRoutesRepository {
  /// All saved routes, most recently saved last.
  Future<List<SavedRoute>> savedRoutes();

  /// Stores a route; returns true when it was newly added.
  Future<bool> save({required int osmId, required String name});

  /// Removes a saved route; returns true when it existed.
  Future<bool> forget(int osmId);

  /// Whether [osmId] is saved.
  Future<bool> isSaved(int osmId);
}

/// Temporary, **unencrypted** file-backed implementation (see library docs).
class FileSavedRoutesRepository implements SavedRoutesRepository {
  FileSavedRoutesRepository({required this.file, DateTime Function()? now})
      : _now = now ?? (() => DateTime.now().toUtc());

  /// The JSON file in the app documents directory.
  final File file;
  final DateTime Function() _now;

  /// Serialises read-modify-write cycles so concurrent `save` calls cannot
  /// interleave and corrupt the file.
  final AsyncMutex _lock = AsyncMutex();

  File get _tmpFile => File('${file.path}.tmp');

  /// Lock-free load used by the write path (which already holds the lock).
  Future<Map<int, SavedRoute>> _loadUnlocked() async {
    if (!await file.exists()) return {};
    final text = await file.readAsString();
    if (text.trim().isEmpty) return {};
    try {
      final decoded = jsonDecode(text);
      if (decoded is! Map<String, Object?>) {
        throw const FormatException('saved routes file is not a JSON object');
      }
      final list = decoded['saved_routes'] as List<Object?>? ?? const [];
      final map = <int, SavedRoute>{};
      for (final entry in list) {
        final route = SavedRoute.fromJson(entry! as Map<String, Object?>);
        map[route.osmId] = route;
      }
      return map;
    } on FormatException {
      await _renameCorruptAside();
      return {};
    } on TypeError {
      await _renameCorruptAside();
      return {};
    }
  }

  /// A corrupt file must not take the saved routes down with it: rename it
  /// aside for inspection and start an empty store.
  Future<void> _renameCorruptAside() async {
    try {
      if (await file.exists()) {
        final stamp = DateTime.now().toUtc().millisecondsSinceEpoch;
        await file.rename('${file.path}.corrupt-$stamp');
      }
    } on FileSystemException {
      // Best effort; the empty store is written over it anyway.
    }
  }

  Future<Map<int, SavedRoute>> _load() => _lock.run(_loadUnlocked);

  /// Atomic write: temp file + rename, so a crash mid-write leaves the
  /// previous file (or the temp) — never a torn `saved_routes.json`.
  Future<void> _writeUnlocked(Map<int, SavedRoute> routes) async {
    await file.parent.create(recursive: true);
    // Saved routes are device-local and re-creatable by re-saving; keep the
    // file out of iCloud backups (no-op on non-iOS platforms).
    await excludeFromIcloudBackup(file.path);
    final ordered = routes.values.toList()
      ..sort((a, b) => a.savedAt.compareTo(b.savedAt));
    await _tmpFile.writeAsString(
      jsonEncode({
        'format_version': 1,
        'note': 'TEMPORARY unencrypted store for saved route references only. '
            'Never store recorded GPS tracks here; replaced by the '
            'SQLCipher vault from the Rust core.',
        'saved_routes': [for (final r in ordered) r.toJson()],
      }),
      flush: true,
    );
    await _tmpFile.rename(file.path);
  }

  @override
  Future<List<SavedRoute>> savedRoutes() async {
    final map = await _load();
    final list = map.values.toList()
      ..sort((a, b) => a.savedAt.compareTo(b.savedAt));
    return list;
  }

  @override
  Future<bool> save({required int osmId, required String name}) =>
      _lock.run(() async {
        final routes = await _loadUnlocked();
        final existed = routes.containsKey(osmId);
        routes[osmId] = SavedRoute(
          osmId: osmId,
          name: name,
          savedAt: existed ? routes[osmId]!.savedAt : _now().toIso8601String(),
        );
        await _writeUnlocked(routes);
        return !existed;
      });

  @override
  Future<bool> forget(int osmId) => _lock.run(() async {
        final routes = await _loadUnlocked();
        final existed = routes.remove(osmId) != null;
        if (existed) {
          await _writeUnlocked(routes);
        }
        return existed;
      });

  @override
  Future<bool> isSaved(int osmId) async => (await _load()).containsKey(osmId);
}
