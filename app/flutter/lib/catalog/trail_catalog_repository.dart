/// Read-only access to the offline trail catalog (`catalog.sqlite`).
///
/// The catalog ships as a regional pack built by the pipeline (§3.3,
/// schema version 2): a `routes` table with one row per polyline (a route
/// with several separate parts has several rows sharing one `osm_id`,
/// `segment_no` 0 being the longest), bounding boxes and binary geometry,
/// plus an `route_rtree` R-tree for bounding-box lookups. A polyline
/// crossing the antimeridian is a single `routes` row whose wrapped bounds
/// have `min_lon > max_lon`, and one R-tree row spanning the full
/// longitude range (-180, 180) so any viewport finds it. The catalog is
/// opened strictly read-only — the app never writes to a pack file.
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
  /// Requires the catalog's schema version 2 (the `meta` table's
  /// `schema_version` value); anything older or unknown is rejected, since
  /// field semantics differ across versions. Throws [CatalogException] when
  /// the file is missing or not a supported catalog. With [autoClose] false
  /// the caller owns [Database.close]; the default closes it when the
  /// repository is closed. Use [close] when done.
  factory TrailCatalogRepository.open(
    File file, {
    bool autoClose = true,
  }) {
    if (!file.existsSync()) {
      throw CatalogException('catalog file not found: ${file.path}');
    }
    final db = sqlite3.open(file.path, mode: OpenMode.readOnly);
    try {
      final versionRow =
          db.select("SELECT value FROM meta WHERE key = 'schema_version'");
      if (versionRow.isEmpty) {
        throw CatalogException('not a supported catalog (no schema_version)');
      }
      final version = versionRow.first['value'] as String?;
      if (version != '2') {
        throw CatalogException(
            'unsupported catalog schema_version: ${version ?? 'null'} '
            '(this app supports 2)');
      }
      final hasGeometry = db.select(
          "SELECT 1 FROM sqlite_master WHERE type='table' AND name='routes'");
      if (hasGeometry.isEmpty) {
        throw CatalogException('not a supported catalog (no routes table)');
      }
      return TrailCatalogRepository._(db, file);
    } on CatalogException {
      db.close();
      rethrow;
    } on SqliteException catch (e) {
      db.close();
      throw CatalogException('cannot read catalog: ${e.message}');
    }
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
  /// A route appears once even when it consists of several rows (separate
  /// polylines). A viewport crossing the antimeridian (`minLon > maxLon`)
  /// is split into its west and east halves; the matching ids are unioned
  /// and the rows are grouped once, so a route found on both sides appears
  /// exactly once with all of its polylines.
  ///
  /// Note: the pipeline stores an antimeridian-crossing polyline as one
  /// R-tree row spanning the full longitude range, so such a route matches
  /// every viewport at its latitude; the exact extent is in the route's
  /// wrapped bounds (`min_lon > max_lon`) for callers that need to filter.
  List<CatalogRoute> routesInBoundingBox(CatalogBoundingBox box) {
    List<int> ids;
    if (box.minLon > box.maxLon) {
      // Antimeridian viewport: lon in [minLon, 180] or [-180, maxLon].
      final westIds = _rtreeIds(CatalogBoundingBox(
        minLat: box.minLat,
        maxLat: box.maxLat,
        minLon: box.minLon,
        maxLon: 180.0,
      ));
      final eastIds = _rtreeIds(CatalogBoundingBox(
        minLat: box.minLat,
        maxLat: box.maxLat,
        minLon: -180.0,
        maxLon: box.maxLon,
      ));
      ids = {...westIds, ...eastIds}.toList();
    } else {
      ids = _rtreeIds(box);
    }
    if (ids.isEmpty) return const [];
    final rows = _rowsForIds(ids);
    return _routesFromRows(rows);
  }

  /// Route ids whose R-tree rectangles intersect [box]. DISTINCT because a
  /// route may consist of several polylines and hence several `routes`
  /// rows, each with its own R-tree entry under its own id.
  List<int> _rtreeIds(CatalogBoundingBox box) {
    final idRows = _db.select('''
      SELECT DISTINCT route_rtree.id
      FROM route_rtree
      WHERE route_rtree.min_lat <= ? AND route_rtree.max_lat >= ?
        AND route_rtree.min_lon <= ? AND route_rtree.max_lon >= ?
    ''', [
      box.maxLat,
      box.minLat,
      box.maxLon,
      box.minLon,
    ]);
    return [for (final row in idRows) row['id'] as int];
  }

  List<Row> _rowsForIds(List<int> ids) {
    return _db.select('''
      SELECT id, osm_id, segment_no, name, ref, distance_m, is_loop,
             min_lat, max_lat, min_lon, max_lon, tags_json, geometry
      FROM routes
      WHERE id IN (${ids.map((_) => '?').join(',')})
      ORDER BY osm_id, segment_no, name COLLATE NOCASE
    ''', ids);
  }

  /// Returns one route by its stable [osmId], or null.
  ///
  /// Catalog-internal `routes.id` values are row numbers that change on
  /// every catalog rebuild; saved routes must key on `osm_id`.
  CatalogRoute? routeByOsmId(int osmId) {
    final rows = _db.select('''
      SELECT id, osm_id, segment_no, name, ref, distance_m, is_loop,
             min_lat, max_lat, min_lon, max_lon, tags_json, geometry
      FROM routes WHERE osm_id = ?
      ORDER BY segment_no
    ''', [osmId]);
    if (rows.isEmpty) return null;
    return _routesFromRows(rows).first;
  }

  /// Groups raw rows into one [CatalogRoute] per `osm_id`.
  List<CatalogRoute> _routesFromRows(List<Row> rows) {
    final groups = <int, List<Row>>{};
    for (final row in rows) {
      final osmId = (row['osm_id'] as int?) ?? 0;
      groups.putIfAbsent(osmId, () => []).add(row);
    }
    final routes = <CatalogRoute>[];
    for (final osmId in groups.keys.toList()..sort()) {
      final group = groups[osmId]!;
      // Rows are ordered by segment_no; segment 0 is the longest polyline
      // and carries the route's primary name/ref.
      group.sort(
          (a, b) => (a['segment_no'] as int).compareTo(b['segment_no'] as int));
      final primary = group.first;
      final polylines = <List<double>>[];
      for (final row in group) {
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
        polylines.add(points);
      }
      routes.add(CatalogRoute(
        id: primary['id'] as int,
        osmId: osmId,
        name: _nonEmptyOf(group, 'name'),
        ref: _nonEmptyOf(group, 'ref'),
        distanceM: [
          for (final row in group) (row['distance_m'] as num?)?.toDouble() ?? 0,
        ].fold(0.0, (sum, d) => sum + d),
        isLoop: ((primary['is_loop'] as int?) ?? 0) != 0,
        minLat: [
          for (final row in group) (row['min_lat'] as num).toDouble(),
        ].reduce((a, b) => a < b ? a : b),
        maxLat: [
          for (final row in group) (row['max_lat'] as num).toDouble(),
        ].reduce((a, b) => a > b ? a : b),
        minLon: [
          for (final row in group) (row['min_lon'] as num).toDouble(),
        ].reduce((a, b) => a < b ? a : b),
        maxLon: [
          for (final row in group) (row['max_lon'] as num).toDouble(),
        ].reduce((a, b) => a > b ? a : b),
        tags: parseTagsJson(primary['tags_json'] as String?),
        polylines: polylines,
      ));
    }
    routes.sort((a, b) =>
        a.displayName.toLowerCase().compareTo(b.displayName.toLowerCase()));
    return routes;
  }

  /// First non-empty value of [column] among [rows] (rows are ordered
  /// primary segment first).
  String _nonEmptyOf(List<Row> rows, String column) {
    for (final row in rows) {
      final value = row[column] as String?;
      if (value != null && value.isNotEmpty) return value;
    }
    return '';
  }
}
