/// Narrow-phone (360x640 dp) layout tests for the sheets.
///
/// Layout overflow throws inside widget tests, so a sheet that lays out at
/// this size without failing has no "RIGHT OVERFLOWED BY ..." stripe on a
/// narrow phone.
library;

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:opentrail/catalog/catalog_route.dart';
import 'package:opentrail/catalog/saved_routes_repository.dart';
import 'package:opentrail/catalog/trail_catalog_repository.dart';
import 'package:opentrail/catalog/trail_catalog_screen.dart';
import 'package:opentrail/lands/land_regulations.dart';
import 'package:opentrail/lands/land_regulations_sheet.dart';
import 'package:path/path.dart' as p;

/// Sets the test surface to a 360x640 dp phone.
void _usePhoneSurface(WidgetTester tester) {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = const Size(360, 640);
  addTearDown(tester.view.reset);
}

/// In-memory saved routes: file IO does not complete inside the widget
/// test's fake-async zone.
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
  Future<bool> forget(int osmId) async => _routes.remove(osmId) != null;

  @override
  Future<bool> isSaved(int osmId) async => _routes.containsKey(osmId);
}

void main() {
  group('sheets on a 360x640 phone', () {
    late TrailCatalogRepository repository;
    late List<CatalogRoute> routes;

    setUp(() {
      repository = TrailCatalogRepository.open(
        File(p.join('test', 'fixtures', 'catalog.sqlite')),
      );
      routes = repository.routesInBoundingBox(const CatalogBoundingBox(
        minLat: -90,
        maxLat: 90,
        minLon: -180,
        maxLon: 180,
      ));
    });

    tearDown(() => repository.close());

    testWidgets('trail catalog sheet lays out without overflow',
        (tester) async {
      _usePhoneSurface(tester);
      expect(routes, isNotEmpty,
          reason: 'regenerate test/fixtures/catalog.sqlite; the layout test '
              'needs the real pipeline fixture');
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: TrailCatalogSheet(
            controller: TrailCatalogController(
              repository: repository,
              savedRoutes: _FakeSavedRoutes(),
            ),
            area: const CatalogBoundingBox(
              minLat: -90,
              maxLat: 90,
              minLon: -180,
              maxLon: 180,
            ),
          ),
        ),
      ));
      await tester.pump();
      await tester.pump();

      expect(
          find.text('Trails in this area (${routes.length})'), findsOneWidget);
      // List rows fit: at least one route tile rendered fully on the
      // narrow surface.
      expect(find.byType(ListTile), findsWidgets);
    });

    testWidgets('trail route detail sheet lays out without overflow',
        (tester) async {
      _usePhoneSurface(tester);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: TrailRouteDetailSheet(
              route: routes.first,
              controller: TrailCatalogController(
                repository: repository,
                savedRoutes: _FakeSavedRoutes(),
              ),
            ),
          ),
        ),
      ));
      await tester.pump();
      await tester.pump();

      expect(find.text(routes.first.displayName), findsOneWidget);
      expect(find.text('Save for offline'), findsOneWidget);
    });

    testWidgets('land regulations sheet (found) lays out without overflow',
        (tester) async {
      _usePhoneSurface(tester);
      final agency = await LandRegulationsRepository().agencyById('usfs');
      final outcome = PublicLandsLookupOutcome.found(
        lookup: LandRegulationLookup(
          agency: agency,
          unitName: 'Arapaho and Roosevelt National Forests, Boulder Ranger '
              'District — a deliberately long unit name',
          snapshotDate: '2026-12-08',
          disclaimer:
              'OpenTrail is an aid, not an authority. Verify with the agency.',
        ),
      );
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: LandRegulationsSheet(outcome: outcome),
          ),
        ),
      ));
      await tester.pump();
      await tester.pump();

      expect(find.text('U.S. Forest Service'), findsOneWidget);
      expect(find.text('Live alerts'), findsOneWidget);
      expect(find.text('Source data'), findsOneWidget);
    });

    testWidgets(
        'land regulations sheet (layer missing) lays out without overflow',
        (tester) async {
      _usePhoneSurface(tester);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: LandRegulationsSheet(
              outcome: const PublicLandsLookupOutcome.layerMissing(
                message:
                    'Public-land boundaries are not on this map yet. Install '
                    'the "Public Lands" regional pack and switch the map '
                    'style to the public-lands overlay to inspect land '
                    'agencies here.',
              ),
            ),
          ),
        ),
      ));
      await tester.pump();
      await tester.pump();

      expect(find.text('Public lands not installed'), findsOneWidget);
      final title = tester.getRect(find.text('Public lands not installed'));
      expect(title.right <= 360 + precisionErrorTolerance, isTrue,
          reason: 'sheet title stays inside the 360dp screen');
    });
  });
}
