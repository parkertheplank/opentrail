import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:opentrail/packs/manifest_signature_verifier.dart';
import 'package:opentrail/packs/pack_downloader.dart';
import 'package:opentrail/packs/pack_manifest.dart';
import 'package:opentrail/packs/pack_service.dart';
import 'package:opentrail/packs/pack_store.dart';
import 'package:opentrail/packs/pack_verifier.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

/// Test-only in-process HTTP server with Range support, serving one pack
/// file at `$base/us-test-region/pmtiles/base.pmtiles`.
class _PackTestServer {
  _PackTestServer();

  late final HttpServer server;
  late final String base;

  final List<String> rangeHeaders = [];

  /// Bytes served for the pack path; when null the mirror answers 404.
  Uint8List? body;

  /// When set, the body is streamed in 4 KB chunks with this delay between
  /// chunks — used to make cancellation deterministic.
  Duration? chunkDelay;

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = 'http://127.0.0.1:${server.port}';
    server.listen((request) async {
      final range = request.headers.value(HttpHeaders.rangeHeader);
      if (range != null) rangeHeaders.add(range);
      final wantsPack = request.uri.path.endsWith('base.pmtiles');
      if (!wantsPack || body == null) {
        request.response.statusCode = 404;
        await request.response.close();
        return;
      }
      var statusCode = 200;
      var slice = body!;
      if (range != null && range.startsWith('bytes=')) {
        final startText = range.substring(6).split('-').first;
        final start = int.tryParse(startText) ?? 0;
        statusCode = 206;
        slice = Uint8List.sublistView(body!, start);
      }
      request.response.statusCode = statusCode;
      request.response.contentLength = slice.length;
      final delay = chunkDelay;
      if (delay == null) {
        request.response.add(slice);
        await request.response.close();
      } else {
        final chunks = <Uint8List>[
          for (var i = 0; i < slice.length; i += 4096)
            Uint8List.sublistView(slice, i, (i + 4096).clamp(0, slice.length)),
        ];
        var index = 0;
        await request.response.addStream(
          (() async* {
            while (index < chunks.length) {
              yield chunks[index++];
              await Future<void>.delayed(delay);
            }
          })(),
        );
        await request.response.close();
      }
    });
  }

  Future<void> stop() => server.close(force: true);
}

PackManifest _manifestWith({
  required String sha256,
  required int size,
  required List<String> mirrors,
}) {
  return PackManifest(
    formatVersion: kManifestFormatVersion,
    region: 'us-test-region',
    createdAt: '2026-12-08T00:00:00Z',
    mirrors: mirrors,
    entries: [
      PackEntry(
        id: 'test-base',
        region: 'us-test-region',
        kind: 'pmtiles',
        filename: 'base.pmtiles',
        sizeBytes: size,
        sha256: sha256,
        builtAt: '2026-12-08T00:00:00Z',
        mirrors: mirrors,
      ),
    ],
  );
}

PackEntry _entry(PackManifest manifest) => manifest.entries.single;

/// SHA-256 of in-memory bytes via a temp file (exercises the streaming path).
Future<String> _shaOf(List<int> bytes) async {
  final dir = Directory.systemTemp.createTempSync('opentrail-sha');
  try {
    final file = File(p.join(dir.path, 'bytes'))..writeAsBytesSync(bytes);
    return await sha256OfFile(file);
  } finally {
    dir.deleteSync(recursive: true);
  }
}

Directory _tempDir() {
  final dir = Directory.systemTemp.createTempSync('opentrail-pack-test');
  addTearDown(() => dir.deleteSync(recursive: true));
  return dir;
}

void main() {
  test('download verifies, renames into place, and records progress', () async {
    final server = _PackTestServer();
    final payload = Uint8List.fromList(List.generate(4096, (i) => i % 251));
    server.body = payload;
    await server.start();
    addTearDown(server.stop);

    final temp = _tempDir();
    final dest = Directory(p.join(temp.path, 'packs'));
    final manifest = _manifestWith(
      sha256: await _shaOf(payload),
      size: payload.length,
      mirrors: [server.base],
    );
    final entry = _entry(manifest);

    final downloader = PackDownloader();
    final progress = <int>[];
    final file = await downloader.download(
      urlFor: (mirrorBase) => entry.urlOnMirror(mirrorBase),
      mirrorBaseUrls: entry.mirrors,
      filename: entry.filename,
      totalBytes: entry.sizeBytes,
      sha256: entry.sha256,
      destinationDirectory: dest,
      onProgress: (pr) => progress.add(pr.bytesDownloaded),
    );

    expect(file.path, p.join(dest.path, 'base.pmtiles'));
    expect(await file.exists(), isTrue);
    expect(await sha256OfFile(file), entry.sha256);
    // No leftover temp file.
    expect(File('${file.path}.part').existsSync(), isFalse);
    // Progress reached the full size and finished.
    expect(progress.last, payload.length);
  });

  test('resume after interruption continues from the partial temp file',
      () async {
    final server = _PackTestServer();
    final payload = Uint8List.fromList(List.generate(8192, (i) => i % 251));
    server.body = payload;
    await server.start();
    addTearDown(server.stop);

    final temp = _tempDir();
    final sha = await _shaOf(payload);
    final manifest = _manifestWith(
      sha256: sha,
      size: payload.length,
      mirrors: [server.base],
    );
    final entry = _entry(manifest);
    final dest = Directory(p.join(temp.path, 'packs'));

    // Simulate an interrupted prior run: a partial temp file with the first
    // 1000 bytes.
    final part = File(p.join(dest.path, 'base.pmtiles.part'));
    await dest.create(recursive: true);
    await part.writeAsBytes(payload.sublist(0, 1000));

    final downloader = PackDownloader();
    final file = await downloader.download(
      urlFor: (mirrorBase) => entry.urlOnMirror(mirrorBase),
      mirrorBaseUrls: entry.mirrors,
      filename: entry.filename,
      totalBytes: entry.sizeBytes,
      sha256: entry.sha256,
      destinationDirectory: dest,
    );

    expect(file.existsSync(), isTrue);
    expect(await sha256OfFile(file), sha);
    // The downloader resumed: it must have asked for the remaining bytes.
    expect(server.rangeHeaders, contains('bytes=1000-'));
    expect(file.lengthSync(), payload.length);
  });

  test('mirror failover: first mirror fails, second serves the pack', () async {
    final dead = _PackTestServer();
    dead.body = null; // serves 404
    await dead.start();
    addTearDown(dead.stop);

    final good = _PackTestServer();
    final payload = Uint8List.fromList(List.generate(2048, (i) => i % 251));
    good.body = payload;
    await good.start();
    addTearDown(good.stop);

    final temp = _tempDir();
    final sha = await _shaOf(payload);
    final manifest = _manifestWith(
      sha256: sha,
      size: payload.length,
      mirrors: [dead.base, good.base],
    );
    final entry = _entry(manifest);
    final dest = Directory(p.join(temp.path, 'packs'));

    final downloader = PackDownloader();
    final file = await downloader.download(
      urlFor: (mirrorBase) => entry.urlOnMirror(mirrorBase),
      mirrorBaseUrls: entry.mirrors,
      filename: entry.filename,
      totalBytes: entry.sizeBytes,
      sha256: entry.sha256,
      destinationDirectory: dest,
    );

    expect(file.existsSync(), isTrue);
    expect(file.path, p.join(dest.path, 'base.pmtiles'));
    expect(await sha256OfFile(file), sha);
  });

  test('SHA-256 mismatch is rejected and leaves no final file', () async {
    final server = _PackTestServer();
    final payload = Uint8List.fromList(List.generate(1024, (i) => i % 251));
    server.body = payload;
    await server.start();
    addTearDown(server.stop);

    final temp = _tempDir();
    // Wrong digest on purpose.
    final wrongSha = 'aa' * 32;
    final manifest = _manifestWith(
      sha256: wrongSha,
      size: payload.length,
      mirrors: [server.base],
    );
    final entry = _entry(manifest);
    final dest = Directory(p.join(temp.path, 'packs'));

    final downloader = PackDownloader();
    await expectLater(
      downloader.download(
        urlFor: (mirrorBase) => entry.urlOnMirror(mirrorBase),
        mirrorBaseUrls: entry.mirrors,
        filename: entry.filename,
        totalBytes: entry.sizeBytes,
        sha256: entry.sha256,
        destinationDirectory: dest,
      ),
      throwsA(isA<PackDownloadException>()),
    );

    expect(File(p.join(dest.path, 'base.pmtiles')).existsSync(), isFalse,
        reason: 'a corrupt download must never look complete');
    expect(File(p.join(dest.path, 'base.pmtiles.part')).existsSync(), isFalse,
        reason: 'corrupt prefix is deleted, never resumed');
  });

  test('download flow refuses to start without a signature verifier', () async {
    final temp = _tempDir();
    final packStore =
        PackStore(directory: Directory(p.join(temp.path, 'packs')));
    final service = PackService(
      packStore: packStore,
      destinationDirectory: packStore.directory,
      // No signatureVerifier injected: FFI verifier not wired yet.
    );

    // Fetching a manifest must refuse outright.
    await expectLater(
      service.fetchSignedManifest(
          Uri.parse('https://mirror.example/manifest.json')),
      throwsA(isA<SignatureVerifierMissing>()),
    );

    // Downloading an entry (even from a verified-looking manifest) must
    // refuse too: no bytes hit the disk.
    final server = _PackTestServer();
    server.body = Uint8List.fromList(utf8.encode('pretend pack'));
    await server.start();
    addTearDown(server.stop);
    final manifest = _manifestWith(
      sha256: 'bb' * 32,
      size: 12,
      mirrors: [server.base],
    );
    await expectLater(
      service.downloadPack(entry: manifest.entries.single),
      throwsA(isA<SignatureVerifierMissing>()),
    );
    expect(packStore.directory.existsSync(), isFalse,
        reason: 'no download may happen without the signature gate');
  });

  test('tampered installed file is detected by the pack store', () async {
    final temp = _tempDir();
    final store = PackStore(directory: Directory(p.join(temp.path, 'packs')));
    final payload = Uint8List.fromList(List.generate(512, (i) => i % 251));
    final file = File(p.join(store.directory.path, 'base.pmtiles'));
    await store.directory.create(recursive: true);
    await file.writeAsBytes(payload);
    final sha = await sha256OfFile(file);

    await store.recordInstall(
      id: 'test-base',
      region: 'us-test-region',
      file: file,
      size: payload.length,
      sha256: sha,
      kind: 'pmtiles',
      installedAtIso: '2026-12-08T00:00:00Z',
    );

    // Ready before tampering.
    expect(await store.isPackReady('test-base'), isTrue);

    // Flip a byte.
    final tampered = List<int>.from(payload)..[0] ^= 0xFF;
    await file.writeAsBytes(tampered, mode: FileMode.writeOnly);

    final reports = await store.checkIntegrity();
    expect(reports, hasLength(1));
    expect(reports.single.state, PackIntegrity.modified);

    // Size change is caught even by the cheap check.
    await file.writeAsBytes([...tampered, 0], mode: FileMode.writeOnly);
    expect(await store.isPackReady('test-base'), isFalse);

    // Missing file.
    await file.delete();
    expect(await store.isPackReady('test-base'), isFalse);
    final afterDelete = await store.checkIntegrity();
    expect(afterDelete.single.state, PackIntegrity.missing);
  });

  test('constant-time compare treats digests case-insensitively and rejects',
      () {
    expect(constantTimeHexEquals('AB' * 32, 'ab' * 32), isTrue);
    expect(constantTimeHexEquals('ab' * 32, 'ac' * 32), isFalse);
    expect(constantTimeHexEquals('ab' * 32, 'ab' * 31), isFalse);
  });

  test('cancellation deletes the temp file and leaves no final file', () async {
    final server = _PackTestServer();
    // A payload streamed slowly (4 KB chunks) so cancellation lands
    // mid-transfer deterministically.
    final payload =
        Uint8List.fromList(List.generate(256 * 1024, (i) => i % 251));
    server.body = payload;
    await server.start();
    addTearDown(server.stop);

    final temp = _tempDir();
    final sha = await _shaOf(payload);
    final manifest = _manifestWith(
      sha256: sha,
      size: payload.length,
      mirrors: [server.base],
    );
    final entry = _entry(manifest);
    final dest = Directory(p.join(temp.path, 'packs'));

    final cancel = PackDownloadCancel();
    final downloader = PackDownloader();
    server.chunkDelay = const Duration(milliseconds: 20);
    final download = downloader.download(
      urlFor: (mirrorBase) => entry.urlOnMirror(mirrorBase),
      mirrorBaseUrls: entry.mirrors,
      filename: entry.filename,
      totalBytes: entry.sizeBytes,
      sha256: entry.sha256,
      destinationDirectory: dest,
      cancel: cancel,
    );
    // Wait for the transfer to start, then cancel.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    cancel.cancel();
    await expectLater(download, throwsA(isA<PackDownloadException>()));
    expect(File(p.join(dest.path, 'base.pmtiles')).existsSync(), isFalse);
    expect(File(p.join(dest.path, 'base.pmtiles.part')).existsSync(), isFalse);
  });

  test('manifest parse round-trips the Rust field names', () {
    const json = '''
    {
      "format_version": 1,
      "region": "us-test-region",
      "created_at": "2026-12-08T00:00:00Z",
      "mirrors": ["https://mirror.example.com/opentrail"],
      "entries": [{
        "id": "test-base",
        "region": "us-test-region",
        "kind": "pmtiles",
        "filename": "base.pmtiles",
        "size_bytes": 1234,
        "sha256": "abababab",
        "built_at": "2026-12-08T00:00:00Z",
        "mirrors": ["https://mirror.example.com/opentrail"]
      }]
    }''';
    final manifest = PackManifest.parse(json);
    final entry = manifest.entries.single;
    expect(entry.sizeBytes, 1234);
    expect(entry.sha256, 'abababab');
    expect(
      entry.urlOnMirror('https://mirror.example.com/opentrail'),
      Uri.parse(
          'https://mirror.example.com/opentrail/us-test-region/pmtiles/base.pmtiles'),
    );
    // Trailing slash on the mirror base is tolerated.
    expect(
      entry.urlOnMirror('https://mirror.example.com/opentrail/').toString(),
      'https://mirror.example.com/opentrail/us-test-region/pmtiles/base.pmtiles',
    );

    final signedJson = '''
    {"manifest": $json, "public_key": "${'00' * 32}", "signature": "${'00' * 64}"}
    ''';
    final signed = SignedPackManifest.parse(signedJson);
    expect(signed.manifest.region, 'us-test-region');
    expect(signed.publicKey.length, 64);
    expect(signed.signature.length, 128);
  });

  test('fake signature verifier accepts and rejects', () async {
    final signed = SignedPackManifest.parse(jsonEncode({
      'manifest': {
        'format_version': 1,
        'region': 'r',
        'created_at': '2026-12-08T00:00:00Z',
        'mirrors': <String>[],
        'entries': <Object?>[],
      },
      'public_key': '00' * 32,
      'signature': '00' * 64,
    }));

    final accepting = ManifestSignatureVerifierForTests();
    expect(await accepting.verify(signed), ManifestSignatureResult.valid);

    final rejecting = ManifestSignatureVerifierForTests(acceptAll: false);
    await expectLater(
      rejecting.verify(signed),
      throwsA(isA<ManifestSignatureException>()),
    );
  });

  test('sqlite3 is available with rtree support for catalog tests', () {
    final db = sqlite3.openInMemory();
    db.execute(
        'CREATE VIRTUAL TABLE route_rtree USING rtree(id, min_lat, max_lat, min_lon, max_lon)');
    db.close();
  });
}
