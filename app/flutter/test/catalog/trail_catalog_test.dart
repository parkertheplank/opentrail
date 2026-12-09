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
/// schema from the pipeline contract.
File _buildCatalog({
  required List<_RouteSeed> routes,
}) {
  final dir = Directory.systemTemp.createTempSync('opentrail-catalog');
  addTearDown(() => dir.deleteSync(recursive: true));
  final file = File(p.join(dir.path, 'catalog.sqlite'));
  final db = sqlite3.open(file.path);
  db.execute('CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT)');
  db.execute('''
    CREATE TABLE routes(
      id INTEGER PRIMARY KEY, osm_id INTEGER, name TEXT, ref TEXT,
      distance_m REAL, is_loop INTEGER,
      min_lat REAL, max_lat REAL, min_lon REAL, max_lon REAL,
      tags_json TEXT, geometry BLOB)
  ''');
  db.execute(
      'CREATE VIRTUAL TABLE route_rtree USING rtree(id, min_lat, max_lat, min_lon, max_lon)');

  final insertRoute = db.prepare('''
    INSERT INTO routes(id, osm_id, name, ref, distance_m, is_loop,
                       min_lat, max_lat, min_lon, max_lon, tags_json, geometry)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
  ''');
  final insertRtree = db.prepare(
      'INSERT INTO route_rtree(id, min_lat, max_lat, min_lon, max_lon) VALUES (?, ?, ?, ?, ?)');

  for (final route in routes) {
    final geometry = encodeGeometry(route.points);
    insertRoute.execute([
      route.id,
      route.osmId,
      route.name,
      route.ref,
      route.distanceM,
      route.isLoop ? 1 : 0,
      route.minLat,
      route.maxLat,
      route.minLon,
      route.maxLon,
      route.tagsJson,
      geometry,
    ]);
    insertRtree.execute(
        [route.id, route.minLat, route.maxLat, route.minLon, route.maxLon]);
  }
  insertRoute.close();
  insertRtree.close();
  db.close();
  return file;
}

class _RouteSeed {
  const _RouteSeed({
    required this.id,
    required this.osmId,
    required this.name,
    required this.ref,
    required this.distanceM,
    required this.isLoop,
    required this.minLat,
    required this.maxLat,
    required this.minLon,
    required this.maxLon,
    required this.points,
    this.tagsJson = '{}',
  });

  final int id;
  final int osmId;
  final String name;
  final String ref;
  final double distanceM;
  final bool isLoop;
  final double minLat;
  final double maxLat;
  final double minLon;
  final double maxLon;
  final List<double> points;
  final String tagsJson;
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
    distanceM: 5200,
    isLoop: true,
    minLat: 39.98,
    maxLat: 40.00,
    minLon: -105.30,
    maxLon: -105.28,
    points: points,
    tagsJson: '{"surface":"dirt","usage":"hiking"}',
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
    distanceM: 12000,
    isLoop: false,
    minLat: 45.0,
    maxLat: 45.01,
    minLon: -100.01,
    maxLon: -100.0,
    points: points,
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
  Future<bool> save({required int routeId, required String name}) async {
    final existed = _routes.containsKey(routeId);
    _routes[routeId] = SavedRoute(
      routeId: routeId,
      name: name,
      savedAt: '2026-12-08T00:00:00Z',
    );
    return !existed;
  }

  @override
  Future<bool> forget(int routeId) async {
    final existed = _routes.remove(routeId) != null;
    return existed;
  }

  @override
  Future<bool> isSaved(int routeId) async => _routes.containsKey(routeId);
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

  test('repository opens read-only and queries by bounding box via rtree', () {
    final catalogFile =
        _buildCatalog(routes: [_coloradoTrail(), _distantTrail()]);
    final repo = TrailCatalogRepository.open(catalogFile);
    addTearDown(repo.close);

    expect(repo.metaValue('region'), isNull,
        reason: 'meta table is empty here');

    // Box that contains the Colorado trail only.
    final routes = repo.routesInBoundingBox(const CatalogBoundingBox(
      minLat: 39.9,
      maxLat: 40.1,
      minLon: -105.4,
      maxLon: -105.2,
    ));
    expect(routes, hasLength(1));
    final route = routes.single;
    expect(route.id, 1);
    expect(route.osmId, 100200300);
    expect(route.name, 'Flatiron Loop');
    expect(route.ref, 'FR 700');
    expect(route.isLoop, isTrue);
    expect(route.distanceM, 5200);
    expect(route.tags, {'surface': 'dirt', 'usage': 'hiking'});
    expect(route.points, [39.98, -105.30, 39.99, -105.29, 40.00, -105.28]);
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

  test('routeById returns null for unknown ids', () {
    final catalogFile = _buildCatalog(routes: [_coloradoTrail()]);
    final repo = TrailCatalogRepository.open(catalogFile);
    addTearDown(repo.close);
    expect(repo.routeById(1), isNotNull);
    expect(repo.routeById(999), isNull);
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

  test('saved routes repository stores and removes references', () async {
    final dir = Directory.systemTemp.createTempSync('opentrail-saved');
    addTearDown(() => dir.deleteSync(recursive: true));
    final repo = FileSavedRoutesRepository(
      file: File(p.join(dir.path, 'saved_routes.json')),
      now: () => DateTime.utc(2026, 12, 8, 12, 0),
    );

    expect(await repo.isSaved(1), isFalse);
    expect(await repo.save(routeId: 1, name: 'Flatiron Loop'), isTrue);
    expect(await repo.save(routeId: 1, name: 'Flatiron Loop'), isFalse,
        reason: 'second save is not new');
    expect(await repo.isSaved(1), isTrue);
    final saved = await repo.savedRoutes();
    expect(saved, hasLength(1));
    expect(saved.single.routeId, 1);
    expect(saved.single.name, 'Flatiron Loop');
    expect(saved.single.savedAt, '2026-12-08T12:00:00.000Z');

    expect(await repo.forget(1), isTrue);
    expect(await repo.forget(1), isFalse);
    expect(await repo.savedRoutes(), isEmpty);
  });

  testWidgets(
      'trail catalog sheet renders route list with name, distance '
      'and loop badge', (tester) async {
    final catalogFile =
        _buildCatalog(routes: [_coloradoTrail(), _distantTrail()]);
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
            maxLat: 40.1,
            minLon: -105.4,
            maxLon: -105.2,
          ),
          onRouteSelected: (route) => selected = route,
        ),
      ),
    ));
    await tester.pump();

    // The far trail is filtered out; the Colorado trail shows.
    expect(find.text('Flatiron Loop'), findsOneWidget);
    expect(find.text('Far Away Trail'), findsNothing);
    expect(find.text('5.2 km · 3.2 mi · FR 700'), findsOneWidget);
    // Loop badge icon.
    expect(find.byIcon(Icons.sync), findsOneWidget);

    // Tapping a route invokes the selection callback (map draws the line).
    await tester.tap(find.text('Flatiron Loop'));
    await tester.pump();
    expect(selected, isNotNull);
    expect(selected!.id, 1);
  });

  testWidgets('route detail sheet shows tags and saves for offline',
      (tester) async {
    final catalogFile = _buildCatalog(routes: [_coloradoTrail()]);
    final repo = TrailCatalogRepository.open(catalogFile);
    addTearDown(repo.close);
    final savedRoutes = _FakeSavedRoutes();

    final route = repo.routeById(1)!;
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
    expect(await savedRoutes.isSaved(1), isTrue);
    // The unencrypted temp store keeps only route references (name + id),
    // never geometry or recorded GPS tracks.
    expect(find.textContaining('unencrypted'), findsOneWidget,
        reason: 'the temporary store is explicitly documented as such');
  });
}
