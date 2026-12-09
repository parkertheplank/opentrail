/// Opens a real `catalog.sqlite` produced by the pipeline (not a
/// hand-written fixture).
///
/// The committed file `test/fixtures/catalog.sqlite` was built by the
/// merged pipeline CLI from the pipeline's own PBF test fixture. To
/// regenerate it from the repo root:
///
/// ```
/// cargo run -p opentrail-pipeline -- build-catalog \
///     --input pipeline/test-fixtures/mini.osm.pbf \
///     --output app/flutter/test/fixtures/catalog.sqlite \
///     --min-distance-m 0
/// ```
///
/// It exercises the exact schema the pipeline writes (version 2, binary
/// geometry blobs, `route_rtree`) end to end against the Dart reader.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:opentrail/catalog/trail_catalog_repository.dart';
import 'package:path/path.dart' as p;

void main() {
  final catalogFile = File(p.join('test', 'fixtures', 'catalog.sqlite'));

  test('opens the pipeline-built catalog and reads its routes', () {
    expect(catalogFile.existsSync(), isTrue,
        reason: 'regenerate with the cargo command in this file\'s header');
    final repo = TrailCatalogRepository.open(catalogFile);
    addTearDown(repo.close);

    expect(repo.metaValue('schema_version'), '2');
    expect(repo.metaValue('source'), 'pipeline/test-fixtures/mini.osm.pbf');

    // A viewport over the fixture's area (the mini PBF builds trails near
    // 45.0N, 10.0E) finds the assembled routes.
    final routes = repo.routesInBoundingBox(const CatalogBoundingBox(
      minLat: 44.9,
      maxLat: 45.1,
      minLon: 9.9,
      maxLon: 10.1,
    ));
    expect(routes, isNotEmpty);
    expect(
      routes.map((r) => r.osmId),
      containsAll([301, 302, 303, 304]),
    );

    // Relation 302 is a two-part route: one CatalogRoute, two polylines,
    // summed distance.
    final gap = repo.routeByOsmId(302)!;
    expect(gap.name, 'Fixture Gap Trail');
    expect(gap.polylines, hasLength(2));
    expect(gap.distanceM, closeTo(157.226 * 2, 0.1));

    // Geometry decodes: the first point of relation 301.
    final ridge = repo.routeByOsmId(301)!;
    expect(ridge.ref, 'RT-1');
    expect(ridge.polylines.single.first, 45.0);
    expect(ridge.polylines.single[1], 10.0);
  });
}
