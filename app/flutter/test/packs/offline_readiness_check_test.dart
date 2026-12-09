import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:opentrail/packs/offline_readiness_check.dart';
import 'package:opentrail/packs/pack_store.dart';
import 'package:path/path.dart' as p;

Directory _tempDir() {
  final dir = Directory.systemTemp.createTempSync('opentrail-readiness');
  addTearDown(() => dir.deleteSync(recursive: true));
  return dir;
}

InstalledPack _pack({
  required String id,
  required String region,
  required String kind,
  required String filename,
}) {
  final dir = _tempDir();
  final file = File(p.join(dir.path, filename))..writeAsBytesSync([1, 2, 3]);
  return InstalledPack(
    id: id,
    region: region,
    path: file.path,
    size: 3,
    sha256: 'ab' * 32,
    installedAt: '2026-12-08T00:00:00Z',
    kind: kind,
  );
}

void main() {
  test('readiness reports each capability against the region packs', () async {
    final region = 'us-test-region';
    final packs = [
      _pack(
          id: 'test-base',
          region: region,
          kind: 'pmtiles',
          filename: 'base.pmtiles'),
      _pack(
          id: 'test-dem',
          region: region,
          kind: 'pmtiles',
          filename: 'dem.pmtiles'),
      _pack(
          id: 'test-lands',
          region: region,
          kind: 'pmtiles',
          filename: 'lands.pmtiles'),
      _pack(
          id: 'test-graph',
          region: region,
          kind: 'otg',
          filename: 'trails.otg'),
    ];

    // Build a real store index through recordInstall (files already exist
    // in per-pack temp dirs created by _pack).
    final storeDir = _tempDir();
    final store = PackStore(directory: storeDir);
    for (final pack in packs) {
      await store.recordInstall(
        id: pack.id,
        region: pack.region,
        file: File(pack.path),
        size: pack.size,
        sha256: pack.sha256,
        kind: pack.kind,
        builtAt: '2026-12-08T00:00:00Z',
        installedAtIso: pack.installedAt,
      );
    }

    final check = OfflineReadinessCheck(
      packStore: store,
      regionForBoundingBox: (box) =>
          box.minLat > 38 && box.maxLat < 41 ? region : null,
    );

    final inside = await check.check(const AreaBoundingBox(
      minLat: 39.0,
      maxLat: 39.5,
      minLon: -106.0,
      maxLon: -105.0,
    ));
    expect(inside.region, region);
    expect(inside.allPresent, isTrue);
    for (final line in inside.lines) {
      expect(line.present, isTrue, reason: line.message);
      expect(line.message, contains('installed (test-'));
    }

    final outside = await check.check(const AreaBoundingBox(
      minLat: 50.0,
      maxLat: 51.0,
      minLon: 5.0,
      maxLon: 6.0,
    ));
    expect(outside.region, isNull);
    expect(outside.allPresent, isFalse);
    for (final line in outside.lines) {
      expect(line.present, isFalse);
      expect(line.message, contains('no pack region covers this area'));
    }
  });

  test('missing capability is reported honestly per line', () async {
    final region = 'us-test-region';
    final dir = _tempDir();
    final baseFile = File(p.join(dir.path, 'base.pmtiles'))
      ..writeAsBytesSync([1, 2, 3]);
    final store = PackStore(directory: _tempDir());
    await store.recordInstall(
      id: 'test-base',
      region: region,
      file: baseFile,
      size: 3,
      sha256: 'ab' * 32,
      kind: 'pmtiles',
      builtAt: '2026-12-08T00:00:00Z',
    );
    final check = OfflineReadinessCheck(
      packStore: store,
      regionForBoundingBox: (_) => region,
    );
    final result = await check.check(const AreaBoundingBox(
      minLat: 39.0,
      maxLat: 39.5,
      minLon: -106.0,
      maxLon: -105.0,
    ));
    final present = result.lines.where((l) => l.present).toList();
    final missing = result.lines.where((l) => !l.present).toList();
    expect(present, hasLength(1));
    expect(present.single.capability, PackCapability.vectorBase);
    expect(
      missing.map((l) => l.capability),
      containsAll(<PackCapability>[
        PackCapability.demTerrain,
        PackCapability.publicLands,
        PackCapability.trailGraph,
      ]),
    );
  });
}
