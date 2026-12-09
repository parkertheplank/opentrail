import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:opentrail/lands/land_regulations.dart';
import 'package:opentrail/lands/land_regulations_sheet.dart';
import 'package:opentrail/lands/public_lands_feature_query.dart';

/// Asset bundle fake serving the bundled rules JSON without needing the
/// real asset pipeline in tests.
class _FakeAssetBundle extends CachingAssetBundle {
  @override
  Future<ByteData> load(String key) async => ByteData(0);

  @override
  Future<String> loadString(String key, {bool cache = true}) async =>
      jsonEncode(_rulesetJson);
}

const _rulesetJson = {
  'ruleset_id': 'us-public-lands',
  'version': 1,
  'snapshot_date': '2026-12-08',
  'region': 'us',
  'disclaimer':
      'OpenTrail is an aid, not an authority. Verify with the agency.',
  'agencies': [
    {
      'id': 'usfs',
      'name': 'U.S. Forest Service',
      'data_source': 'USFS boundaries',
      'data_url': 'https://data.fs.usda.gov/geodata/',
      'live_alerts_url': 'https://www.fs.usda.gov/alerts',
      'notes': 'Rules differ per national forest.',
      'typical_rules': {
        'dispersed_camping_days': 14,
        'campfire_note': 'Stage I/II fire restrictions common in summer.',
      },
    },
    {
      'id': 'nps',
      'name': 'National Park Service',
      'data_source': 'NPS boundaries',
      'data_url': 'https://irma.nps.gov/DataStore/',
      'live_alerts_url': 'https://www.nps.gov/aboutus/news/index.htm',
      'notes': 'Camping only in designated sites in most parks.',
      'typical_rules': {
        'dispersed_camping': 'Rarely allowed.',
      },
    },
  ],
};

/// Fake feature query with canned features.
class _FakeFeatureQuery implements PublicLandsFeatureQuery {
  _FakeFeatureQuery({
    this.features = const [],
    this.layerLoaded = true,
  });

  List<RenderedLandFeature> features;
  bool layerLoaded;

  @override
  Future<List<RenderedLandFeature>> featuresAt({
    required double lat,
    required double lon,
  }) async =>
      features;

  @override
  bool get isLayerLoaded => layerLoaded;
}

void main() {
  test(
      'ruleset repository loads from the injected bundle and looks up '
      'agencies by id', () async {
    final repo = LandRegulationsRepository(bundle: _FakeAssetBundle());
    final ruleset = await repo.loadRuleset();
    expect(ruleset.rulesetId, 'us-public-lands');
    expect(ruleset.snapshotDate, '2026-12-08');
    expect(ruleset.agencies, hasLength(2));

    final usfs = await repo.agencyById('usfs');
    expect(usfs, isNotNull);
    expect(usfs!.name, 'U.S. Forest Service');
    expect(usfs.liveAlertsUrl, 'https://www.fs.usda.gov/alerts');
    expect(usfs.dataUrl, 'https://data.fs.usda.gov/geodata/');
    expect(usfs.typicalRules.fields['dispersed_camping_days'], '14');
    expect(usfs.typicalRules.fields['campfire_note'],
        contains('Stage I/II fire restrictions'));

    // Case-insensitive lookup.
    expect((await repo.agencyById('NPS'))!.name, 'National Park Service');
    // Unknown id returns null, never throws.
    expect(await repo.agencyById('unknown-agency'), isNull);
  });

  test('public-land feature properties are normalized across key variants', () {
    expect(
      PublicLandFeature.fromProperties(
          {'agency': 'usfs', 'unit_name': 'Arapaho'}),
      isNotNull,
    );
    final feature =
        PublicLandFeature.fromProperties({'type': 'NPS', 'park_name': 'RMNP'})!;
    expect(feature.agencyId, 'nps');
    expect(feature.unitName, 'RMNP');
    expect(PublicLandFeature.fromProperties({}), isNull);
  });

  test(
      'tap lookup over a layer that is not installed reports the layer as '
      'missing, not empty', () async {
    final inspector = PublicLandsInspector(
      repository: LandRegulationsRepository(bundle: _FakeAssetBundle()),
      featureQuery: _FakeFeatureQuery(layerLoaded: false),
    );
    final outcome = await inspector.lookupAtPoint(lat: 40.0, lon: -105.0);
    expect(outcome.kind, 'layer_missing');
    expect(outcome.message, isNotNull);
  });

  testWidgets(
      'land regulations sheet shows agency, snapshot date and '
      'disclaimer', (tester) async {
    final inspector = PublicLandsInspector(
      repository: LandRegulationsRepository(bundle: _FakeAssetBundle()),
      featureQuery: _FakeFeatureQuery(
        features: [
          RenderedLandFeature(
            properties: {'agency': 'usfs', 'unit_name': 'Arapaho-Roosevelt NF'},
          ),
        ],
      ),
    );
    final outcome = await inspector.lookupAtPoint(lat: 40.0, lon: -105.0);
    expect(outcome.kind, 'found');

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: LandRegulationsSheet(outcome: outcome),
        ),
      ),
    ));

    // Agency name and unit name.
    expect(find.text('U.S. Forest Service'), findsOneWidget);
    expect(find.text('Arapaho-Roosevelt NF'), findsOneWidget);
    // Typical rules rendered.
    expect(find.textContaining('Stage I/II fire restrictions'), findsOneWidget);
    // Snapshot date and disclaimer (honesty rule).
    expect(find.textContaining('Rules snapshot: 2026-12-08'), findsOneWidget);
    expect(find.textContaining('OpenTrail is an aid, not an authority'),
        findsOneWidget);
    // Deep links.
    expect(find.text('Live alerts'), findsOneWidget);
    expect(find.text('Source data'), findsOneWidget);
  });

  testWidgets(
      'layer-missing sheet says plainly that the pack is not '
      'installed', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: LandRegulationsSheet(
          outcome: const PublicLandsLookupOutcome.layerMissing(
            message: 'Public-land boundaries are not on this map yet.',
          ),
        ),
      ),
    ));
    expect(find.text('Public lands not installed'), findsOneWidget);
    expect(
      find.text('Public-land boundaries are not on this map yet.'),
      findsOneWidget,
    );
  });

  testWidgets('tap on non-public land explains it instead of an empty sheet',
      (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(
        body: LandRegulationsSheet(
            outcome: PublicLandsLookupOutcome.notPublicLand()),
      ),
    ));
    expect(find.text('Not mapped public land'), findsOneWidget);
    expect(find.textContaining('private or unmapped land'), findsOneWidget);
  });

  test('unknown agency id in feature properties is surfaced honestly',
      () async {
    final inspector = PublicLandsInspector(
      repository: LandRegulationsRepository(bundle: _FakeAssetBundle()),
      featureQuery: _FakeFeatureQuery(
        features: [
          RenderedLandFeature(
            properties: {'agency': 'tribal-trust', 'unit_name': 'Somewhere'},
          ),
        ],
      ),
    );
    final outcome = await inspector.lookupAtPoint(lat: 40.0, lon: -105.0);
    expect(outcome.kind, 'found');
    expect(outcome.lookup!.agency, isNull);
    expect(outcome.lookup!.unitName, 'Somewhere');
  });
}
