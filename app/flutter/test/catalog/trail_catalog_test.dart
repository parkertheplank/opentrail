import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:opentrail/catalog/catalog_route.dart';
import 'package:opentrail/catalog/saved_routes_repository.dart';
import 'package:opentrail/catalog/trail_catalog_repository.dart';
import 'package:opentrail/catalog/trail_catalog_screen.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

/// Builds a catalog.sqlite in a temp directory following the exact Phase 1
/// schema version 2 from the pipeline contract.
File _buildCatalog({
  required List<_RouteSeed> routes,
  String? schemaVersion = '2',
}) {
  final dir = Directory.systemTemp.createTempSync('opentrail-catalog');
  addTearDown(() => dir.deleteSync(recursive: true));
  final file = File(p.join(dir.path, 'catalog.sqlite'));
  final db = sqlite3.open(file.path);
  db.execute('CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT)');
  db.execute("INSERT INTO meta(key, value) VALUES ('schema_version', ?)",
      [schemaVersion]);
  db.execute("INSERT INTO meta(key, value) VALUES ('built_at', "
      "'2026-12-08T00:00:00Z')");
  db.execute("INSERT INTO meta(key, value) VALUES ('source', 'test')");
  db.execute('''
    CREATE TABLE routes(
      id INTEGER PRIMARY KEY, osm_id INTEGER NOT NULL,
      segment_no INTEGER NOT NULL, name TEXT, ref TEXT,
      distance_m REAL NOT NULL, is_loop INTEGER NOT NULL,
      min_lat REAL NOT NULL, max_lat REAL NOT NULL,
      min_lon REAL NOT NULL, max_lon REAL NOT NULL,
      tags_json TEXT NOT NULL, geometry BLOB NOT NULL)
  ''');
  db.execute('CREATE INDEX idx_routes_osm_id ON routes (osm_id)');
  db.execute(
      'CREATE VIRTUAL TABLE route_rtree USING rtree(id, min_lat, max_lat, min_lon, max_lon)');

  final insertRoute = db.prepare('''
    INSERT INTO routes(id, osm_id, segment_no, name, ref, distance_m, is_loop,
                       min_lat, max_lat, min_lon, max_lon, tags_json, geometry)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
  ''');
  final insertRtree = db.prepare(
      'INSERT INTO route_rtree(id, min_lat, max_lat, min_lon, max_lon) VALUES (?, ?, ?, ?, ?)');

  var rowId = 0;
  for (final route in routes) {
    for (final segment in route.segments) {
      final geometry = encodeGeometry(segment.points);
      // Each polyline row gets its own routes.id (PRIMARY KEY); the R-tree
      // references that row id.
      rowId++;
      insertRoute.execute([
        rowId,
        route.osmId,
        segment.segmentNo,
        route.name,
        route.ref,
        segment.distanceM,
        route.isLoop ? 1 : 0,
        segment.minLat,
        segment.maxLat,
        segment.minLon,
        segment.maxLon,
        route.tagsJson,
        geometry,
      ]);
      // R-tree row for this polyline's own id (one per `routes` row; a
      // polyline crossing the antimeridian gets a single row spanning the
      // whole world, with the wrapped bounds kept in `routes`).
      insertRtree.execute([
        rowId,
        segment.minLat,
        segment.maxLat,
        route.rtreeMinLon ?? segment.minLon,
        route.rtreeMaxLon ?? segment.maxLon
      ]);
    }
  }
  insertRoute.close();
  insertRtree.close();
  db.close();
  return file;
}

/// One polyline row of a route seed.
class _SegmentSeed {
  const _SegmentSeed({
    required this.segmentNo,
    required this.points,
    required this.distanceM,
    required this.minLat,
    required this.maxLat,
    required this.minLon,
    required this.maxLon,
  });

  final int segmentNo;
  final List<double> points;
  final double distanceM;
  final double minLat;
  final double maxLat;
  final double minLon;
  final double maxLon;
}

class _RouteSeed {
  const _RouteSeed({
    required this.id,
    required this.osmId,
    required this.name,
    required this.ref,
    required this.isLoop,
    required this.tagsJson,
    required this.segments,
    this.rtreeMinLon,
    this.rtreeMaxLon,
  });

  final int id;
  final int osmId;
  final String name;
  final String ref;
  final bool isLoop;
  final String tagsJson;
  final List<_SegmentSeed> segments;

  /// Override for the R-tree longitude range (used by the antimeridian
  /// fixture, whose single R-tree row spans the whole world). When null
  /// each segment uses its own `[minLon, maxLon]`.
  final double? rtreeMinLon;
  final double? rtreeMaxLon;
}

_RouteSeed _coloradoTrail() {
  // A short line around Boulder, CO.
  const points = [
    39.98,
    -105.30,
    39.99,
    -105.29,
    40.00,
    -105.28,
  ];
  return _RouteSeed(
    id: 1,
    osmId: 100200300,
    name: 'Flatiron Loop',
    ref: 'FR 700',
    isLoop: true,
    tagsJson: '{"surface":"dirt","usage":"hiking"}',
    segments: [
      _SegmentSeed(
        segmentNo: 0,
        points: points,
        distanceM: 5200,
        minLat: 39.98,
        maxLat: 40.00,
        minLon: -105.30,
        maxLon: -105.28,
      ),
    ],
  );
}

_RouteSeed _distantTrail() {
  // Well outside the test bounding box.
  const points = [45.0, -100.0, 45.01, -100.01];
  return _RouteSeed(
    id: 2,
    osmId: 100200301,
    name: 'Far Away Trail',
    ref: '',
    isLoop: false,
    tagsJson: '{}',
    segments: [
      _SegmentSeed(
        segmentNo: 0,
        points: points,
        distanceM: 12000,
        minLat: 45.0,
        maxLat: 45.01,
        minLon: -100.01,
        maxLon: -100.0,
      ),
    ],
  );
}

/// A route stored as two rows (two separate polylines) sharing one osm_id.
_RouteSeed _splitTrail() {
  return _RouteSeed(
    id: 3,
    osmId: 100200302,
    name: 'Two Part Trail',
    ref: 'TPT',
    isLoop: false,
    tagsJson: '{}',
    segments: [
      _SegmentSeed(
        segmentNo: 0,
        points: [40.10, -105.40, 40.11, -105.39],
        distanceM: 2000,
        minLat: 40.10,
        maxLat: 40.11,
        minLon: -105.40,
        maxLon: -105.39,
      ),
      _SegmentSeed(
        segmentNo: 1,
        points: [40.20, -105.35, 40.21, -105.34],
        distanceM: 3000,
        minLat: 40.20,
        maxLat: 40.21,
        minLon: -105.35,
        maxLon: -105.34,
      ),
    ],
  );
}

/// A polyline crossing the antimeridian, in the pipeline's actual
/// representation (verified against `pipeline/cli/tests/integration.rs::`
/// `build_catalog_antimeridian_two_rtree_rows`): SQLite's R-tree requires
/// unique ids, so there is **one** `routes` row whose wrapped bounds have
/// `min_lon > max_lon`, and **one** R-tree row spanning the full longitude
/// range (-180, 180) so a bbox query on either side of the date line finds
/// it. Longitudes in `geometry` stay wrapped to [-180, 180].
_RouteSeed _antimeridianTrail() {
  return _RouteSeed(
    id: 4,
    osmId: 100200303,
    name: 'Date Line Trail',
    ref: 'DLT',
    isLoop: false,
    tagsJson: '{}',
    segments: [
      _SegmentSeed(
        segmentNo: 0,
        points: [
          45.000, 179.999, //
          45.000, 180.000, //
          45.001, -179.999, //
          45.002, -179.998,
        ],
        distanceM: 4000,
        minLat: 45.0,
        maxLat: 45.002,
        // Wrapped bounds: min_lon > max_lon signals the crossing.
        minLon: 179.999,
        maxLon: -179.998,
      ),
    ],
    rtreeMinLon: -180.0,
    rtreeMaxLon: 180.0,
  );
}

/// In-memory saved routes for widget tests: real file IO does not complete
/// inside the widget test's fake-async zone, and the file-backed
/// repository is covered by the plain (non-widget) test above.
class _FakeSavedRoutes implements SavedRoutesRepository {
  final Map<int, SavedRoute> _routes = {};

  @override
  Future<List<SavedRoute>> savedRoutes() async => _routes.values.toList();

  @override
  Future<bool> save({required int osmId, required String name}) async {
    final existed = _routes.containsKey(osmId);
    _routes[osmId] = SavedRoute(
      osmId: osmId,
      name: name,
      savedAt: '2026-12-08T00:00:00Z',
    );
    return !existed;
  }

  @override
  Future<bool> forget(int osmId) async {
    final existed = _routes.remove(osmId) != null;
    return existed;
  }

  @override
  Future<bool> isSaved(int osmId) async => _routes.containsKey(osmId);
}

void main() {
  test('geometry blob decodes little-endian u32 count + f64 lat/lon pairs', () {
    const points = [39.5, -105.5, 39.75, -105.25];
    final blob = encodeGeometry(points);
    final byteData = ByteData.sublistView(blob);
    // Count is the first little-endian u32.
    expect(byteData.getUint32(0, Endian.little), 2);
    // First lat/lon pair matches exactly.
    expect(byteData.getFloat64(4, Endian.little), 39.5);
    expect(byteData.getFloat64(12, Endian.little), -105.5);
    // Round trip through the decoder under test.
    expect(decodeGeometry(blob), points);
  });

  test('truncated geometry blob is rejected, not silently truncated', () {
    final blob = encodeGeometry([39.5, -105.5, 39.75, -105.25]);
    expect(() => decodeGeometry(blob.sublist(0, 10)), throwsFormatException);
    expect(() => decodeGeometry(blob.sublist(0, 3)), throwsFormatException);
  });

  test('trailing bytes in a geometry blob are rejected', () {
    final blob = encodeGeometry([39.5, -105.5, 39.75, -105.25]);
    // The Rust encoder never produces trailing bytes; one extra byte must
    // be an error, not silent acceptance.
    final withTrailing = Uint8List.fromList([...blob, 0]);
    expect(() => decodeGeometry(withTrailing), throwsFormatException);
  });

  test('repository opens schema version 2 and rejects other versions', () {
    final good = _buildCatalog(routes: [_coloradoTrail()]);
    final repo = TrailCatalogRepository.open(good);
    addTearDown(repo.close);
    expect(repo.metaValue('schema_version'), '2');

    final old = _buildCatalog(routes: [_coloradoTrail()], schemaVersion: '1');
    expect(
      () => TrailCatalogRepository.open(old),
      throwsA(isA<CatalogException>()),
    );

    final unknown =
        _buildCatalog(routes: [_coloradoTrail()], schemaVersion: '99');
    expect(
      () => TrailCatalogRepository.open(unknown),
      throwsA(isA<CatalogException>()),
    );
  });

  test('queries by bounding box via rtree and returns one entry per route', () {
    final catalogFile = _buildCatalog(
        routes: [_coloradoTrail(), _distantTrail(), _splitTrail()]);
    final repo = TrailCatalogRepository.open(catalogFile);
    addTearDown(repo.close);

    // Box that contains the Colorado trail only.
    final routes = repo.routesInBoundingBox(const CatalogBoundingBox(
      minLat: 39.9,
      maxLat: 40.05,
      minLon: -105.4,
      maxLon: -105.2,
    ));
    expect(routes, hasLength(1));
    final route = routes.single;
    expect(route.osmId, 100200300);
    expect(route.name, 'Flatiron Loop');
    expect(route.ref, 'FR 700');
    expect(route.isLoop, isTrue);
    expect(route.distanceM, 5200);
    expect(route.tags, {'surface': 'dirt', 'usage': 'hiking'});
    expect(route.polylines, [
      [39.98, -105.30, 39.99, -105.29, 40.00, -105.28],
    ]);

    // A multi-polyline route is one list entry with the summed distance
    // and all of its polylines.
    final split = repo.routesInBoundingBox(const CatalogBoundingBox(
      minLat: 40.05,
      maxLat: 40.25,
      minLon: -105.45,
      maxLon: -105.30,
    ));
    expect(split, hasLength(1));
    expect(split.single.osmId, 100200302);
    expect(split.single.name, 'Two Part Trail');
    expect(split.single.distanceM, 5000, reason: '2000 m + 3000 m');
    expect(split.single.polylines, hasLength(2));

    // Box far away finds nothing.
    expect(
      repo
          .routesInBoundingBox(const CatalogBoundingBox(
            minLat: 44.0,
            maxLat: 46.0,
            minLon: -101.0,
            maxLon: -99.0,
          ))
          .length,
      1,
      reason: 'the rtree intersects, so the far trail is found by its own box',
    );
    // A box intersecting nothing finds nothing.
    expect(
      repo.routesInBoundingBox(const CatalogBoundingBox(
        minLat: 0.0,
        maxLat: 1.0,
        minLon: 0.0,
        maxLon: 1.0,
      )),
      isEmpty,
    );
    // A box that only clips the corner still finds the trail (intersects).
    expect(
      repo
          .routesInBoundingBox(const CatalogBoundingBox(
            minLat: 39.995,
            maxLat: 40.005,
            minLon: -105.285,
            maxLon: -105.275,
          ))
          .length,
      1,
    );
  });

  test('a viewport crossing the antimeridian finds the wrapped route', () {
    final catalogFile = _buildCatalog(routes: [_antimeridianTrail()]);
    final repo = TrailCatalogRepository.open(catalogFile);
    addTearDown(repo.close);

    // minLon > maxLon: the viewport spans the antimeridian. The pipeline's
    // single full-span R-tree row matches both halves; the ids are unioned
    // and grouped by osm_id, so the route appears exactly once with all of
    // its polylines.
    final routes = repo.routesInBoundingBox(const CatalogBoundingBox(
      minLat: 44.0,
      maxLat: 46.0,
      minLon: 179.0,
      maxLon: -179.0,
    ));
    expect(routes, hasLength(1));
    expect(routes.single.osmId, 100200303);
    expect(routes.single.name, 'Date Line Trail');
    // The wrapped bounds survive into the model (min_lon > max_lon).
    expect(routes.single.minLon, 179.999);
    expect(routes.single.maxLon, -179.998);
    // The polylines are the stored, wrapped coordinates.
    expect(routes.single.polylines, [
      [
        45.000, 179.999, //
        45.000, 180.000, //
        45.001, -179.999, //
        45.002, -179.998,
      ],
    ]);
  });

  test('a viewport on either side of the antimeridian finds the route once',
      () {
    final catalogFile = _buildCatalog(routes: [_antimeridianTrail()]);
    final repo = TrailCatalogRepository.open(catalogFile);
    addTearDown(repo.close);

    // Ordinary (minLon <= maxLon) viewport on the eastern side.
    final east = repo.routesInBoundingBox(const CatalogBoundingBox(
      minLat: 44.0,
      maxLat: 46.0,
      minLon: 179.5,
      maxLon: 180.0,
    ));
    expect(east, hasLength(1), reason: 'eastern viewport finds the route');
    expect(east.single.osmId, 100200303);

    // Ordinary viewport on the western side of the date line.
    final west = repo.routesInBoundingBox(const CatalogBoundingBox(
      minLat: 44.0,
      maxLat: 46.0,
      minLon: -180.0,
      maxLon: -179.5,
    ));
    expect(west, hasLength(1), reason: 'western viewport finds the route');
    expect(west.single.osmId, 100200303);

    // The two halves are the same single stored row: same polylines.
    expect(west.single.polylines, east.single.polylines);

    // The single R-tree row spans the whole world in longitude, so a
    // viewport far from the date line matches on longitude too — the
    // latitude filter decides. At the route's latitude it is still found
    // (the known overreturn of the one-row representation; the wrapped
    // bounds in `routes` carry the exact extent), and away from its
    // latitude it is not.
    expect(
      repo
          .routesInBoundingBox(const CatalogBoundingBox(
            minLat: 44.0,
            maxLat: 46.0,
            minLon: -100.0,
            maxLon: -99.0,
          ))
          .single
          .osmId,
      100200303,
    );
    expect(
      repo.routesInBoundingBox(const CatalogBoundingBox(
        minLat: 0.0,
        maxLat: 1.0,
        minLon: -100.0,
        maxLon: -99.0,
      )),
      isEmpty,
    );
  });

  test('routeByOsmId looks up by the stable osm id across segments', () {
    final catalogFile =
        _buildCatalog(routes: [_coloradoTrail(), _splitTrail()]);
    final repo = TrailCatalogRepository.open(catalogFile);
    addTearDown(repo.close);

    final route = repo.routeByOsmId(100200302);
    expect(route, isNotNull);
    expect(route!.name, 'Two Part Trail');
    expect(route.polylines, hasLength(2));
    expect(repo.routeByOsmId(999), isNull);
  });

  test('opening a missing or non-catalog file throws a clear error', () {
    final dir = Directory.systemTemp.createTempSync('opentrail-catalog-bad');
    addTearDown(() => dir.deleteSync(recursive: true));
    expect(
      () => TrailCatalogRepository.open(File(p.join(dir.path, 'nope.sqlite'))),
      throwsA(isA<CatalogException>()),
    );
    final notACatalog = File(p.join(dir.path, 'not-catalog.sqlite'));
    final db = sqlite3.open(notACatalog.path);
    db.execute('CREATE TABLE other(x)');
    db.close();
    expect(
      () => TrailCatalogRepository.open(notACatalog),
      throwsA(isA<CatalogException>()),
    );
  });

  test('saved routes repository stores and removes references by osm id',
      () async {
    final dir = Directory.systemTemp.createTempSync('opentrail-saved');
    addTearDown(() => dir.deleteSync(recursive: true));
    final repo = FileSavedRoutesRepository(
      file: File(p.join(dir.path, 'saved_routes.json')),
      now: () => DateTime.utc(2026, 12, 8, 12, 0),
    );

    expect(await repo.isSaved(100200300), isFalse);
    expect(await repo.save(osmId: 100200300, name: 'Flatiron Loop'), isTrue);
    expect(await repo.save(osmId: 100200300, name: 'Flatiron Loop'), isFalse,
        reason: 'second save is not new');
    expect(await repo.isSaved(100200300), isTrue);
    final saved = await repo.savedRoutes();
    expect(saved, hasLength(1));
    expect(saved.single.osmId, 100200300);
    expect(saved.single.name, 'Flatiron Loop');
    expect(saved.single.savedAt, '2026-12-08T12:00:00.000Z');

    expect(await repo.forget(100200300), isTrue);
    expect(await repo.forget(100200300), isFalse);
    expect(await repo.savedRoutes(), isEmpty);
  });

  testWidgets(
      'trail catalog sheet renders route list with name, distance '
      'and loop badge', (tester) async {
    final catalogFile = _buildCatalog(
        routes: [_coloradoTrail(), _distantTrail(), _splitTrail()]);
    final repo = TrailCatalogRepository.open(catalogFile);
    addTearDown(repo.close);
    final dir = Directory.systemTemp.createTempSync('opentrail-saved-w');
    addTearDown(() => dir.deleteSync(recursive: true));
    final savedRoutes = FileSavedRoutesRepository(
      file: File(p.join(dir.path, 'saved_routes.json')),
      now: () => DateTime.utc(2026, 12, 8),
    );

    CatalogRoute? selected;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: TrailCatalogSheet(
          controller: TrailCatalogController(
            repository: repo,
            savedRoutes: savedRoutes,
          ),
          area: const CatalogBoundingBox(
            minLat: 39.9,
            maxLat: 40.05,
            minLon: -105.4,
            maxLon: -105.2,
          ),
          onRouteSelected: (route) => selected = route,
        ),
      ),
    ));
    await tester.pump();

    // The far trail and the two-part trail are filtered out; the Colorado
    // trail shows.
    expect(find.text('Flatiron Loop'), findsOneWidget);
    expect(find.text('Far Away Trail'), findsNothing);
    expect(find.text('Two Part Trail'), findsNothing);
    expect(find.text('5.2 km · 3.2 mi · FR 700'), findsOneWidget);
    // Loop badge icon.
    expect(find.byIcon(Icons.sync), findsOneWidget);

    // Tapping a route invokes the selection callback (map draws the line).
    await tester.tap(find.text('Flatiron Loop'));
    await tester.pump();
    expect(selected, isNotNull);
    expect(selected!.osmId, 100200300);
  });

  testWidgets('route detail sheet shows tags and saves for offline',
      (tester) async {
    final catalogFile = _buildCatalog(routes: [_coloradoTrail()]);
    final repo = TrailCatalogRepository.open(catalogFile);
    addTearDown(repo.close);
    final savedRoutes = _FakeSavedRoutes();

    final route = repo.routeByOsmId(100200300)!;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: TrailRouteDetailSheet(
            route: route,
            controller: TrailCatalogController(
              repository: repo,
              savedRoutes: savedRoutes,
            ),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.text('Flatiron Loop'), findsOneWidget);
    expect(find.text('Distance: 5.2 km · 3.2 mi'), findsOneWidget);
    expect(find.text('surface: dirt'), findsOneWidget);
    expect(find.text('usage: hiking'), findsOneWidget);
    expect(find.text('Loop'), findsOneWidget);
    expect(find.byIcon(Icons.offline_pin), findsOneWidget,
        reason: 'not saved yet');

    await tester.tap(find.text('Save for offline'));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.delete_outline), findsOneWidget,
        reason: 'saved state offers removal');
    // Saved references key on the stable osm id, not the catalog row id.
    expect(await savedRoutes.isSaved(100200300), isTrue);
    // The unencrypted temp store keeps only route references (name + id),
    // never geometry or recorded GPS tracks.
    expect(find.textContaining('unencrypted'), findsOneWidget,
        reason: 'the temporary store is explicitly documented as such');
  });
}
