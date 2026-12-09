/// Read-only access to the offline trail catalog (`catalog.sqlite`).
///
/// The catalog ships as a regional pack built by the pipeline (§3.3): a
/// `routes` table with bounding boxes and binary geometry, plus an
/// `route_rtree` R-tree for bounding-box lookups. It is opened strictly
/// read-only — the app never writes to a pack file.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:sqlite3/sqlite3.dart';

import 'catalog_route.dart';

/// Errors raised while reading the catalog.
class CatalogException implements Exception {
  CatalogException(this.message);

  final String message;

  @override
  String toString() => 'CatalogException: $message';
}

/// Bounding-box query parameters in degrees.
class CatalogBoundingBox {
  const CatalogBoundingBox({
    required this.minLat,
    required this.maxLat,
    required this.minLon,
    required this.maxLon,
  });

  final double minLat;
  final double maxLat;
  final double minLon;
  final double maxLon;
}

/// Queries the offline catalog.
class TrailCatalogRepository {
  TrailCatalogRepository._(this._db, this.file);

  final Database _db;
  final File file;

  /// Opens [file] in read-only mode.
  ///
  /// Throws [CatalogException] when the file is missing or not a valid
  /// catalog (missing `routes` table). With [autoClose] false the caller
  /// owns [Database.close]; the default closes it when the repository is
  /// closed. Use [close] when done.
  factory TrailCatalogRepository.open(
    File file, {
    bool autoClose = true,
  }) {
    if (!file.existsSync()) {
      throw CatalogException('catalog file not found: ${file.path}');
    }
    final db = sqlite3.open(file.path, mode: OpenMode.readOnly);
    final hasRoutes = db.select(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name='routes'");
    if (hasRoutes.isEmpty) {
      db.close();
      throw CatalogException('not a catalog file (no routes table)');
    }
    return TrailCatalogRepository._(db, file);
  }

  /// Closes the underlying database handle.
  void close() => _db.close();

  /// Value of `meta(key)` or null.
  String? metaValue(String key) {
    final rows = _db.select('SELECT value FROM meta WHERE key = ?', [key]);
    if (rows.isEmpty) return null;
    return rows.first['value'] as String?;
  }

  /// Returns routes whose bounding box intersects [box], ordered by name.
  ///
  /// Geometry blobs are decoded eagerly so callers get plain lat/lon data.
  List<CatalogRoute> routesInBoundingBox(CatalogBoundingBox box) {
    // R-tree intersects when the stored rectangles overlap the query box.
    final stmt = _db.prepare('''
      SELECT r.id, r.osm_id, r.name, r.ref, r.distance_m, r.is_loop,
             r.min_lat, r.max_lat, r.min_lon, r.max_lon, r.tags_json, r.geometry
      FROM route_rtree
      JOIN routes AS r ON r.id = route_rtree.id
      WHERE route_rtree.min_lat <= ? AND route_rtree.max_lat >= ?
        AND route_rtree.min_lon <= ? AND route_rtree.max_lon >= ?
      ORDER BY r.name COLLATE NOCASE
    ''');
    final rows = stmt.select([
      box.maxLat,
      box.minLat,
      box.maxLon,
      box.minLon,
    ]);
    try {
      return [
        for (final row in rows) _routeFromRow(row),
      ];
    } finally {
      stmt.close();
    }
  }

  /// Returns one route by id, or null.
  CatalogRoute? routeById(int id) {
    final rows = _db.select('''
      SELECT id, osm_id, name, ref, distance_m, is_loop,
             min_lat, max_lat, min_lon, max_lon, tags_json, geometry
      FROM routes WHERE id = ?
    ''', [id]);
    if (rows.isEmpty) return null;
    return _routeFromRow(rows.first);
  }

  CatalogRoute _routeFromRow(Row row) {
    final geometryColumn = row['geometry'];
    Uint8List blob;
    if (geometryColumn is Uint8List) {
      blob = geometryColumn;
    } else if (geometryColumn is List<int>) {
      blob = Uint8List.fromList(geometryColumn);
    } else {
      throw CatalogException(
          'route ${row['id']} has no geometry blob (type: ${geometryColumn.runtimeType})');
    }
    List<double> points;
    try {
      points = decodeGeometry(blob);
    } on FormatException catch (e) {
      throw CatalogException(e.message);
    }
    return CatalogRoute(
      id: (row['id'] as int),
      osmId: (row['osm_id'] as int?) ?? 0,
      name: (row['name'] as String?) ?? '',
      ref: (row['ref'] as String?) ?? '',
      distanceM: (row['distance_m'] as num?)?.toDouble() ?? 0,
      isLoop: ((row['is_loop'] as int?) ?? 0) != 0,
      minLat: (row['min_lat'] as num).toDouble(),
      maxLat: (row['max_lat'] as num).toDouble(),
      minLon: (row['min_lon'] as num).toDouble(),
      maxLon: (row['max_lon'] as num).toDouble(),
      tags: parseTagsJson(row['tags_json'] as String?),
      points: points,
    );
  }
}
