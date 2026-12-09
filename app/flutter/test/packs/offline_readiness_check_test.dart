import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:opentrail/packs/offline_readiness_check.dart';
import 'package:opentrail/packs/pack_store.dart';
import 'package:opentrail/packs/pack_verifier.dart';
import 'package:path/path.dart' as p;

Directory _tempDir() {
  final dir = Directory.systemTemp.createTempSync('opentrail-readiness');
  addTearDown(() => dir.deleteSync(recursive: true));
  return dir;
}

Future<InstalledPack> _pack({
  required String id,
  required String region,
  required String kind,
  required String filename,
}) async {
  final dir = _tempDir();
  final file = File(p.join(dir.path, filename))..writeAsBytesSync([1, 2, 3]);
  return InstalledPack(
    id: id,
    region: region,
    path: file.path,
    size: 3,
    sha256: await sha256OfFile(file),
    installedAt: '2026-12-08T00:00:00Z',
    kind: kind,
  );
}

void main() {
  test('readiness reports each capability against the region packs', () async {
    final region = 'us-test-region';
    final packs = await Future.wait(<Future<InstalledPack>>[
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
    ]);

    // Build a real store index through recordInstall (the pack files live
    // inside the store directory, as they do in production).
    final storeDir = _tempDir();
    final store = PackStore(directory: storeDir);
    for (final pack in packs) {
      // Move each pack file into the store directory under its own name.
      final basename = pack.path.split(Platform.pathSeparator).last;
      final inStore = File(p.join(storeDir.path, basename))
        ..writeAsBytesSync(File(pack.path).readAsBytesSync());
      await store.recordInstall(
        id: pack.id,
        region: pack.region,
        file: inStore,
        size: pack.size,
        sha256: await sha256OfFile(inStore),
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
    final store = PackStore(directory: _tempDir());
    final baseFile = File(p.join(store.directory.path, 'base.pmtiles'))
      ..writeAsBytesSync([1, 2, 3]);
    await store.recordInstall(
      id: 'test-base',
      region: region,
      file: baseFile,
      size: 3,
      sha256: await sha256OfFile(baseFile),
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

  test('a missing pack file is reported by the readiness check', () async {
    final region = 'us-test-region';
    final store = PackStore(directory: _tempDir());
    final landsFile = File(p.join(store.directory.path, 'lands.pmtiles'))
      ..writeAsBytesSync([1, 2, 3]);
    await store.recordInstall(
      id: 'test-lands',
      region: region,
      file: landsFile,
      size: 3,
      sha256: await sha256OfFile(landsFile),
      kind: 'pmtiles',
      builtAt: '2026-12-08T00:00:00Z',
    );
    final check = OfflineReadinessCheck(
      packStore: store,
      regionForBoundingBox: (_) => region,
    );
    final area = const AreaBoundingBox(
      minLat: 39.0,
      maxLat: 39.5,
      minLon: -106.0,
      maxLon: -105.0,
    );

    // Installed and intact: the lands capability is ready.
    final before = await check.check(area);
    final landsBefore = before.lines
        .singleWhere((l) => l.capability == PackCapability.publicLands);
    expect(landsBefore.present, isTrue, reason: landsBefore.message);

    // The file disappears (deleted cache, failed transfer): the readiness
    // check must stop claiming it is present.
    await landsFile.delete();
    final after = await check.check(area);
    final landsAfter = after.lines
        .singleWhere((l) => l.capability == PackCapability.publicLands);
    expect(landsAfter.present, isFalse);
    expect(landsAfter.message, contains('missing or does not match'));

    // A corrupt file (same size, wrong bytes) is equally not ready: the
    // recorded hash is taken at install time and the file stops matching.
    await landsFile.writeAsBytes([4, 5, 6]);
    final corrupt = await check.check(area);
    final landsCorrupt = corrupt.lines
        .singleWhere((l) => l.capability == PackCapability.publicLands);
    expect(landsCorrupt.present, isFalse);
    expect(landsCorrupt.message, contains('missing or does not match'));

    // Restoring the original bytes makes it ready again (size and mtime
    // cache invalidation must pick the change up).
    await landsFile.writeAsBytes([1, 2, 3]);
    final restored = await check.check(area);
    expect(
      restored.lines
          .singleWhere((l) => l.capability == PackCapability.publicLands)
          .present,
      isTrue,
    );
  });
}
