/// Narrow-phone layout and map-stability tests.
///
/// Everything here pumps at a 360x640 logical surface (a typical narrow
/// Android phone in dp) because layout overflow throws inside widget
/// tests, so a screen that lays out at this size without failing is a
/// screen without the "RIGHT OVERFLOWED BY ..." stripe seen on the phone.
///
/// The map-stability test would have caught the reported green-map bug
/// class: it asserts the embedded map is created once and keeps receiving
/// the same style string across every screen rebuild, so in-flight tile
/// requests are never cancelled and restarted by the UI layer.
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
import 'package:opentrail/map/map_screen.dart';
import 'package:opentrail/packs/app_pack_context.dart';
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

/// Stub map builder: records every style string the screen passes to the
/// map slot and renders an inert box (platform views cannot render in the
/// test binding).
class _RecordingMapBuilder {
  final List<String> styleStrings = [];

  Widget build(String styleUrl) {
    styleStrings.add(styleUrl);
    return const SizedBox.expand();
  }
}

void main() {
  group('map screen on a 360x640 phone', () {
    testWidgets(
        'lays out without overflow, keeps the map mounted, and never '
        'changes the style string across rebuilds', (tester) async {
      _usePhoneSurface(tester);
      final documents = Directory.systemTemp.createTempSync('opentrail-ui');
      addTearDown(() => documents.deleteSync(recursive: true));

      final mapBuilder = _RecordingMapBuilder();
      Element? mapSlotElement;

      await tester.pumpWidget(MaterialApp(
        home: MapScreen(
          packContextFuture:
              Future.value(AppPackContext.overDirectory(documents)),
          mapBuilder: mapBuilder.build,
        ),
      ));
      await tester.pump(); // pack context future resolves -> first setState
      await tester.pump(); // badge state refresh settles
      mapSlotElement = tester.element(find.byKey(kMapWidgetKey));
      final stylesAfterSetup = List<String>.from(mapBuilder.styleStrings);

      // A screen rebuild driven by a style selection must not remount the
      // map (which would destroy the native view and cancel in-flight
      // requests) nor pass a different style string.
      await tester.tap(find.text('Topo Vector'));
      await tester.pump();
      expect(
        identical(tester.element(find.byKey(kMapWidgetKey)), mapSlotElement),
        isTrue,
        reason: 'the map element must survive screen rebuilds; a remount '
            'cancels every in-flight style and tile request',
      );

      // A rebuild driven by the style-load watchdog must behave the same.
      await tester.pump(kStyleLoadWatchdogTimeout);
      await tester.pump();
      expect(
        identical(tester.element(find.byKey(kMapWidgetKey)), mapSlotElement),
        isTrue,
      );

      // Every style the map was ever given is the same constant demo
      // style: a changing per-build style string is exactly the bug that
      // cancels and restarts tile requests forever.
      final styles = mapBuilder.styleStrings;
      expect(styles, isNotEmpty);
      expect(
        styles.every((style) => style == kTopoStyleUrl),
        isTrue,
        reason: 'style string must be stable across rebuilds, got $styles',
      );
      // And the set-up stage alone did not build the map repeatedly: a
      // rebuild loop would show up as one new style entry per frame.
      expect(stylesAfterSetup.length, lessThanOrEqualTo(3),
          reason: 'the map widget is rebuilt a bounded number of times '
              'while the screen settles, not once per frame ($styles)');
    });

    testWidgets(
        'explains the flat demo basemap and reports a failed style '
        'load instead of a silent blank map', (tester) async {
      _usePhoneSurface(tester);
      final documents = Directory.systemTemp.createTempSync('opentrail-ui');
      addTearDown(() => documents.deleteSync(recursive: true));

      await tester.pumpWidget(MaterialApp(
        home: MapScreen(
          packContextFuture:
              Future.value(AppPackContext.overDirectory(documents)),
          mapBuilder: (_) => const SizedBox.expand(),
        ),
      ));
      await tester.pump();
      await tester.pump();

      // The demo style is on screen, so the honest note about its
      // country-level-only data is visible.
      expect(
        find.textContaining('Demo basemap: country-level detail only'),
        findsOneWidget,
      );

      // No style-loaded callback ever arrives (the stub never fires one),
      // so once the watchdog expires the screen says the map could not be
      // loaded instead of leaving an unexplained blank green area.
      await tester.pump(kStyleLoadWatchdogTimeout);
      await tester.pump();
      expect(
        find.textContaining('Map could not be loaded'),
        findsOneWidget,
      );
      expect(find.textContaining('Demo basemap'), findsNothing,
          reason: 'the failure message replaces the demo note');
    });

    testWidgets(
        'top bar wraps instead of overflowing when the badges do '
        'not fit side by side', (tester) async {
      _usePhoneSurface(tester);
      final documents = Directory.systemTemp.createTempSync('opentrail-ui');
      addTearDown(() => documents.deleteSync(recursive: true));

      await tester.pumpWidget(MaterialApp(
        home: MapScreen(
          packContextFuture:
              Future.value(AppPackContext.overDirectory(documents)),
          mapBuilder: (_) => const SizedBox.expand(),
        ),
      ));
      await tester.pump();
      await tester.pump();

      // Both badges are on screen (next to each other on a wide screen,
      // stacked on a narrow one) and neither is clipped.
      expect(find.text('Offline-first · Zero telemetry'), findsOneWidget);
      expect(find.text('Packs: not downloaded'), findsOneWidget);
      final banner =
          tester.getRect(find.text('Offline-first · Zero telemetry'));
      final badge = tester.getRect(find.text('Packs: not downloaded'));
      expect(banner.right <= 360 + precisionErrorTolerance, isTrue,
          reason: 'banner text stays inside the 360dp screen');
      expect(badge.right <= 360 + precisionErrorTolerance, isTrue,
          reason: 'pack badge stays inside the 360dp screen');
    });
  });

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
      final agency = await repositoryForRules().agencyById('usfs');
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

/// Repository over the same bundled ruleset asset the app ships, used to
/// build a realistic "found" outcome for the sheet layout test.
LandRegulationsRepository repositoryForRules() => LandRegulationsRepository();
