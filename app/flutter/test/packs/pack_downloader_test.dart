import 'dart:async';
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

  /// Number of requests received for any path.
  int requestCount = 0;

  /// Bytes served for the pack path; when null the mirror answers 404.
  Uint8List? body;

  /// Bytes served for every other path (used for manifest documents); when
  /// null other paths answer 404.
  Uint8List? otherBody;

  /// When set, the body is streamed in 4 KB chunks with this delay between
  /// chunks — used to make cancellation deterministic.
  Duration? chunkDelay;

  /// When set, Range responses serve the slice starting at this offset (not
  /// the requested one) with a Content-Range claiming it — used to test
  /// wrong-Content-Range handling.
  int? wrongRangeStart;

  /// When true, send one chunk and then stall mid-body (no more chunks, no
  /// close) — used to test the chunk timeout.
  bool stallAfterFirstChunk = false;

  /// When set, the server pauses after yielding this many chunks until
  /// [gate] completes — makes mid-transfer interruption deterministic.
  int? gateAfterChunkCount;
  Completer<void>? gate;

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = 'http://127.0.0.1:${server.port}';
    server.listen((request) async {
      requestCount++;
      final range = request.headers.value(HttpHeaders.rangeHeader);
      if (range != null) rangeHeaders.add(range);
      final wantsPack = request.uri.path.endsWith('base.pmtiles');
      if (wantsPack && body != null) {
        await _servePack(request, body!, range);
        return;
      }
      if (otherBody != null) {
        request.response.statusCode = 200;
        request.response.contentLength = otherBody!.length;
        request.response.add(otherBody!);
        await request.response.close();
        return;
      }
      request.response.statusCode = 404;
      await request.response.close();
    });
  }

  Future<void> _servePack(
      HttpRequest request, Uint8List body, String? range) async {
    var statusCode = 200;
    var slice = body;
    if (range != null && range.startsWith('bytes=')) {
      final startText = range.substring(6).split('-').first;
      final start = int.tryParse(startText) ?? 0;
      statusCode = 206;
      final effectiveStart = wrongRangeStart ?? start;
      slice = Uint8List.sublistView(body, effectiveStart);
      request.response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $effectiveStart-${body.length - 1}/${body.length}',
      );
    }
    request.response.statusCode = statusCode;
    request.response.contentLength = slice.length;
    // Stream chunks as they are yielded, so small bodies still arrive
    // chunk-wise and gating/stalling is observable.
    request.response.bufferOutput = false;
    final delay = chunkDelay;
    if (delay == null && !stallAfterFirstChunk && gateAfterChunkCount == null) {
      request.response.add(slice);
      await request.response.close();
      return;
    }
    final chunks = <Uint8List>[
      for (var i = 0; i < slice.length; i += 4096)
        Uint8List.sublistView(slice, i, (i + 4096).clamp(0, slice.length)),
    ];
    if (stallAfterFirstChunk && chunks.length > 1) {
      // Keep only the first chunk; the body is never finished.
      chunks.removeRange(1, chunks.length);
    }
    var index = 0;
    await request.response.addStream(
      (() async* {
        while (index < chunks.length) {
          yield chunks[index++];
          final gated = gateAfterChunkCount != null &&
              gate != null &&
              index == gateAfterChunkCount &&
              !gate!.isCompleted;
          if (gated) {
            // Hold the body here until the test opens the gate.
            await gate!.future;
          } else {
            await Future<void>.delayed(delay ?? const Duration(seconds: 1));
          }
        }
        if (stallAfterFirstChunk) {
          // A stalled server never closes: leave the response open.
          await Completer<void>().future;
        }
      })(),
    ).catchError((Object _) {});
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

    // With no verifier there is no way to obtain a VerifiedPackEntry (the
    // type is only constructable inside PackService after verification), so
    // the download flow is structurally unreachable; nothing may touch the
    // disk either way.
    final server = _PackTestServer();
    server.body = Uint8List.fromList(utf8.encode('pretend pack'));
    await server.start();
    addTearDown(server.stop);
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

  test('cancellation keeps the .part file so the download can resume',
      () async {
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
    // The partial download survives a cancellation and is resumed below.
    expect(File(p.join(dest.path, 'base.pmtiles.part')).existsSync(), isTrue);
  });

  test('an interrupted download really resumes from the .part file', () async {
    final server = _PackTestServer();
    final payload =
        Uint8List.fromList(List.generate(16 * 1024, (i) => i % 251));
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

    // First attempt: interrupted mid-transfer. The server holds the body
    // after two chunks; once the client has received both (progress
    // callback), the test cancels the download and releases the gate, so
    // the interruption is deterministic — no pre-created .part file.
    final gotTwoChunks = Completer<void>();
    final cancel = PackDownloadCancel();
    final firstAttempt = PackDownloader().download(
      urlFor: (mirrorBase) => entry.urlOnMirror(mirrorBase),
      mirrorBaseUrls: entry.mirrors,
      filename: entry.filename,
      totalBytes: entry.sizeBytes,
      sha256: entry.sha256,
      destinationDirectory: dest,
      cancel: cancel,
      onProgress: (pr) {
        if (pr.bytesDownloaded >= 8192 && !gotTwoChunks.isCompleted) {
          gotTwoChunks.complete();
        }
      },
    );
    server.gateAfterChunkCount = 2;
    server.gate = Completer<void>();
    await gotTwoChunks.future;
    cancel.cancel();
    server.gate!.complete();
    await expectLater(firstAttempt, throwsA(isA<PackDownloadException>()));
    expect(File(p.join(dest.path, 'base.pmtiles')).existsSync(), isFalse);
    final part = File(p.join(dest.path, 'base.pmtiles.part'));
    expect(await part.exists(), isTrue);
    final partialLength = await part.length();
    expect(partialLength, greaterThan(0));
    expect(partialLength, lessThan(payload.length));

    // Second attempt: no cancellation, so it must resume from the partial
    // bytes instead of starting over.
    server.chunkDelay = null;
    server.rangeHeaders.clear();
    final file = await PackDownloader().download(
      urlFor: (mirrorBase) => entry.urlOnMirror(mirrorBase),
      mirrorBaseUrls: entry.mirrors,
      filename: entry.filename,
      totalBytes: entry.sizeBytes,
      sha256: entry.sha256,
      destinationDirectory: dest,
    );
    expect(file.existsSync(), isTrue);
    expect(await sha256OfFile(file), sha);
    expect(server.rangeHeaders, contains('bytes=$partialLength-'),
        reason: 'the resume must continue exactly where the .part file ends');
    expect(file.lengthSync(), payload.length);
  });

  test('mirror failover tries the next mirror after a hash mismatch', () async {
    final bad = _PackTestServer();
    bad.body = Uint8List.fromList(List.generate(1024, (i) => i % 251));
    await bad.start();
    addTearDown(bad.stop);

    final good = _PackTestServer();
    final payload = Uint8List.fromList(List.generate(2048, (i) => i % 251));
    good.body = payload;
    await good.start();
    addTearDown(good.stop);

    final temp = _tempDir();
    final sha = await _shaOf(payload);
    // Both mirrors listed, but the first serves bytes that cannot hash to
    // the expected value.
    final manifest = _manifestWith(
      sha256: sha,
      size: payload.length,
      mirrors: [bad.base, good.base],
    );
    final entry = _entry(manifest);
    final dest = Directory(p.join(temp.path, 'packs'));

    final file = await PackDownloader().download(
      urlFor: (mirrorBase) => entry.urlOnMirror(mirrorBase),
      mirrorBaseUrls: entry.mirrors,
      filename: entry.filename,
      totalBytes: entry.sizeBytes,
      sha256: entry.sha256,
      destinationDirectory: dest,
    );
    expect(await sha256OfFile(file), sha,
        reason: 'the second mirror must not be blocked by the first');
    expect(File('${file.path}.part').existsSync(), isFalse);
  });

  test('a wrong Content-Range restarts the download from zero', () async {
    final server = _PackTestServer();
    final payload = Uint8List.fromList(List.generate(4096, (i) => i % 251));
    server.body = payload;
    // The server answers every Range request with the slice starting at
    // 500 and a Content-Range header claiming start 500, regardless of the
    // requested offset.
    server.wrongRangeStart = 500;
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
    await dest.create(recursive: true);
    await File(p.join(dest.path, 'base.pmtiles.part'))
        .writeAsBytes(payload.sublist(0, 1000));

    final file = await PackDownloader().download(
      urlFor: (mirrorBase) => entry.urlOnMirror(mirrorBase),
      mirrorBaseUrls: entry.mirrors,
      filename: entry.filename,
      totalBytes: entry.sizeBytes,
      sha256: entry.sha256,
      destinationDirectory: dest,
    );
    // The wrong range was rejected and the attempt restarted from zero:
    // the final file is complete and correct.
    expect(file.lengthSync(), payload.length);
    expect(await sha256OfFile(file), sha);
  });

  test('two downloads on one downloader at once both succeed', () async {
    final serverA = _PackTestServer();
    final payloadA = Uint8List.fromList(List.generate(8192, (i) => i % 251));
    serverA.body = payloadA;
    await serverA.start();
    addTearDown(serverA.stop);

    final serverB = _PackTestServer();
    final payloadB = Uint8List.fromList(List.generate(6144, (i) => i % 247));
    serverB.body = payloadB;
    await serverB.start();
    addTearDown(serverB.stop);

    final temp = _tempDir();
    final downloader = PackDownloader();

    // Two concurrent downloads for two different packs on the SAME
    // downloader instance: each gets its own HTTP client, so neither force-
    // closes the other's connection.
    final results = await Future.wait(<Future<File>>[
      downloader.download(
        urlFor: (mirrorBase) =>
            Uri.parse('$mirrorBase/us-region-a/pmtiles/base.pmtiles'),
        mirrorBaseUrls: [serverA.base],
        filename: 'base.pmtiles',
        totalBytes: payloadA.length,
        sha256: await _shaOf(payloadA),
        destinationDirectory: Directory(p.join(temp.path, 'packs-a')),
      ),
      downloader.download(
        urlFor: (mirrorBase) =>
            Uri.parse('$mirrorBase/us-region-b/pmtiles/base.pmtiles'),
        mirrorBaseUrls: [serverB.base],
        filename: 'base.pmtiles',
        totalBytes: payloadB.length,
        sha256: await _shaOf(payloadB),
        destinationDirectory: Directory(p.join(temp.path, 'packs-b')),
      ),
    ]);
    expect(await sha256OfFile(results[0]), await _shaOf(payloadA));
    expect(await sha256OfFile(results[1]), await _shaOf(payloadB));
  });

  test('stalled server is abandoned after the chunk timeout', () async {
    final server = _PackTestServer();
    final payload = Uint8List.fromList(List.generate(8192, (i) => i % 251));
    server.body = payload;
    // Send one chunk, then go silent mid-body.
    server.stallAfterFirstChunk = true;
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

    final downloader = PackDownloader(
      requestTimeout: const Duration(milliseconds: 500),
      chunkTimeout: const Duration(milliseconds: 500),
    );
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

    // A manifest that carries its own public_key must parse fine, but the
    // Dart side never exposes it: the verifying key is pinned in the Rust
    // core and a document must not pick the key it is checked against.
    final signedJson = '''
    {"manifest": $json, "public_key": "${'ef' * 32}", "signature": "${'00' * 64}"}
    ''';
    final signed = SignedPackManifest.parse(signedJson);
    expect(signed.manifest.region, 'us-test-region');
    expect(signed.signature.length, 128);
    // SignedPackManifest exposes no public key at all: the only things a
    // verifier can ever receive are the manifest and the signature, so the
    // document's `public_key` cannot reach it (the verifying key is pinned
    // in the Rust core).

    // The payload text a Rust-backed verifier would pass to
    // `ffi_api::verify_signed_manifest(manifest_json, signature_hex)` is
    // the manifest exactly as signed — compact JSON in document order, not
    // a re-serialization of the parsed model. jsonEncode/Decode round trip
    // preserves key order and integer formatting, matching serde's
    // canonical serialization on the Rust side.
    expect(signed.manifestJson, jsonEncode(jsonDecode(json)));
    expect(signed.manifestJson.contains(' '), isFalse,
        reason: 'the pipeline signs compact JSON; the payload text must '
            'match it byte for byte');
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
      'signature': '00' * 64,
    }));

    final accepting = ManifestSignatureVerifierForTests(acceptAll: true);
    expect(await accepting.verify(signed), ManifestSignatureResult.valid);

    // Defaults to reject: constructing one without acceptAll cannot
    // accidentally turn the signature gate off.
    final rejecting = ManifestSignatureVerifierForTests();
    await expectLater(
      rejecting.verify(signed),
      throwsA(isA<ManifestSignatureException>()),
    );
  });

  test('a manifest with size_bytes = 0 is rejected at parse time', () {
    final json = '''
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
        "size_bytes": 0,
        "sha256": "abababab",
        "built_at": "2026-12-08T00:00:00Z",
        "mirrors": ["https://mirror.example.com/opentrail"]
      }]
    }''';
    expect(() => PackManifest.parse(json), throwsFormatException);
  });

  test('a manifest with an unknown format_version is rejected', () {
    final json = '''
    {
      "format_version": 999,
      "region": "us-test-region",
      "created_at": "2026-12-08T00:00:00Z",
      "mirrors": [],
      "entries": []
    }''';
    expect(() => PackManifest.parse(json), throwsFormatException);
  });

  test('a manifest download refuses non-https mirrors before any request',
      () async {
    final mirrorServer = _PackTestServer();
    final payload = Uint8List.fromList(List.generate(1024, (i) => i % 251));
    mirrorServer.body = payload;
    await mirrorServer.start();
    addTearDown(mirrorServer.stop);

    // The manifest itself is fetched over a local test server (http is a
    // test-environment detail); the mirror list inside it is http, which
    // must be refused.
    final manifestServer = _PackTestServer();
    final manifestJson = jsonEncode({
      'manifest': {
        'format_version': kManifestFormatVersion,
        'region': 'us-test-region',
        'created_at': '2026-12-08T00:00:00Z',
        'mirrors': [mirrorServer.base],
        'entries': [
          {
            'id': 'test-base',
            'region': 'us-test-region',
            'kind': 'pmtiles',
            'filename': 'base.pmtiles',
            'size_bytes': payload.length,
            'sha256': await _shaOf(payload),
            'built_at': '2026-12-08T00:00:00Z',
            'mirrors': [mirrorServer.base],
          }
        ],
      },
      'signature': '00' * 64,
    });
    manifestServer.otherBody = Uint8List.fromList(utf8.encode(manifestJson));
    await manifestServer.start();
    addTearDown(manifestServer.stop);

    final temp = _tempDir();
    final packStore =
        PackStore(directory: Directory(p.join(temp.path, 'packs')));
    final service = PackService(
      packStore: packStore,
      destinationDirectory: packStore.directory,
      signatureVerifier: ManifestSignatureVerifierForTests(acceptAll: true),
    );

    final signed = await service.fetchSignedManifest(
        Uri.parse('${manifestServer.base}/us-test-region/manifest.json'));
    expect(signed.entries, hasLength(1));
    await expectLater(
      service.downloadPack(verified: signed.entries.single),
      throwsA(isA<PackDownloadException>()),
    );
    // No request was ever made to the http mirror.
    expect(mirrorServer.requestCount, 0,
        reason: 'an http mirror must be rejected before use');
  });

  test('a verified manifest entry downloads and installs end to end', () async {
    final mirrorServer = _PackTestServer();
    final payload = Uint8List.fromList(List.generate(1024, (i) => i % 251));
    mirrorServer.body = payload;
    await mirrorServer.start();
    addTearDown(mirrorServer.stop);

    final temp = _tempDir();
    final packStore =
        PackStore(directory: Directory(p.join(temp.path, 'packs')));
    final service = PackService(
      packStore: packStore,
      destinationDirectory: packStore.directory,
      signatureVerifier: ManifestSignatureVerifierForTests(acceptAll: true),
      // The loopback test server is http, so the https-only mirror rule is
      // relaxed for this test only; production keeps the default.
      requireHttpsMirrors: false,
    );

    // Obtain a VerifiedPackEntry through the only legitimate path: fetch a
    // manifest from a local test server and have the fake verifier accept
    // it.
    final manifestServer = _PackTestServer();
    final sha = await _shaOf(payload);
    final manifestJson = jsonEncode({
      'manifest': {
        'format_version': kManifestFormatVersion,
        'region': 'us-test-region',
        'created_at': '2026-12-08T00:00:00Z',
        'mirrors': <String>[],
        'entries': [
          {
            'id': 'test-base',
            'region': 'us-test-region',
            'kind': 'pmtiles',
            'filename': 'base.pmtiles',
            'size_bytes': payload.length,
            'sha256': sha,
            'built_at': '2026-12-08T00:00:00Z',
            'mirrors': [mirrorServer.base],
          }
        ],
      },
      'signature': '00' * 64,
    });
    manifestServer.otherBody = Uint8List.fromList(utf8.encode(manifestJson));
    await manifestServer.start();
    addTearDown(manifestServer.stop);

    final signed = await service.fetchSignedManifest(
        Uri.parse('${manifestServer.base}/us-test-region/manifest.json'));
    final file = await service.downloadPack(verified: signed.entries.single);
    expect(await sha256OfFile(file), sha);
    // The install record carries the manifest's size and hash, so the
    // store now reports the pack as ready.
    expect(await packStore.isPackReady('test-base'), isTrue);
    final packs = await packStore.installedPacks();
    expect(packs.single.size, payload.length);
    expect(packs.single.sha256, sha);
  });

  test('two concurrent recordInstall calls both land in the index', () async {
    final temp = _tempDir();
    final store = PackStore(directory: Directory(p.join(temp.path, 'packs')));
    await store.directory.create(recursive: true);
    final fileA = File(p.join(store.directory.path, 'a.pmtiles'))
      ..writeAsBytesSync([1, 2, 3]);
    final fileB = File(p.join(store.directory.path, 'b.pmtiles'))
      ..writeAsBytesSync([4, 5, 6]);

    await Future.wait(<Future<void>>[
      store.recordInstall(
        id: 'pack-a',
        region: 'r',
        file: fileA,
        size: 3,
        sha256: 'aa' * 32,
        kind: 'pmtiles',
      ),
      store.recordInstall(
        id: 'pack-b',
        region: 'r',
        file: fileB,
        size: 3,
        sha256: 'bb' * 32,
        kind: 'pmtiles',
      ),
    ]);

    final packs = await store.installedPacks();
    expect(packs, hasLength(2));
    expect(packs.map((p) => p.id), containsAll(['pack-a', 'pack-b']));
    // The index is valid JSON with both records.
    expect(
      jsonDecode(await File(p.join(store.directory.path, 'packs.json'))
          .readAsString()),
      isMap,
    );
  });

  test('two concurrent downloadPack calls for one pack join, not race',
      () async {
    final server = _PackTestServer();
    final payload = Uint8List.fromList(List.generate(4096, (i) => i % 251));
    server.body = payload;
    await server.start();
    addTearDown(server.stop);

    final temp = _tempDir();
    final packStore =
        PackStore(directory: Directory(p.join(temp.path, 'packs')));
    final service = PackService(
      packStore: packStore,
      destinationDirectory: packStore.directory,
      signatureVerifier: ManifestSignatureVerifierForTests(acceptAll: true),
      requireHttpsMirrors: false,
    );

    final manifestJson = jsonEncode({
      'manifest': {
        'format_version': kManifestFormatVersion,
        'region': 'us-test-region',
        'created_at': '2026-12-08T00:00:00Z',
        'mirrors': <String>[],
        'entries': [
          {
            'id': 'test-base',
            'region': 'us-test-region',
            'kind': 'pmtiles',
            'filename': 'base.pmtiles',
            'size_bytes': payload.length,
            'sha256': await _shaOf(payload),
            'built_at': '2026-12-08T00:00:00Z',
            'mirrors': [server.base],
          }
        ],
      },
      'signature': '00' * 64,
    });
    final manifestServer = _PackTestServer();
    manifestServer.otherBody = Uint8List.fromList(utf8.encode(manifestJson));
    await manifestServer.start();
    addTearDown(manifestServer.stop);
    final signed = await service.fetchSignedManifest(
        Uri.parse('${manifestServer.base}/us-test-region/manifest.json'));

    // Two downloads for the same pack started at once: the second joins
    // the first instead of opening a second writer on the same .part file.
    final files = await Future.wait(<Future<File>>[
      service.downloadPack(verified: signed.entries.single),
      service.downloadPack(verified: signed.entries.single),
    ]);
    expect(identical(files[0], files[1]), isTrue);
    expect(await sha256OfFile(files[0]), await _shaOf(payload));
    // Exactly one pack request and one install record.
    expect(server.requestCount, 1);
    expect((await packStore.installedPacks()), hasLength(1));
  });

  test('a corrupt packs.json is renamed aside and an empty index starts',
      () async {
    final temp = _tempDir();
    final store = PackStore(directory: Directory(p.join(temp.path, 'packs')));
    await store.directory.create(recursive: true);
    final index = File(p.join(store.directory.path, 'packs.json'));
    await index.writeAsString('{"packs": [ { "id": torn');

    final packs = await store.installedPacks();
    expect(packs, isEmpty,
        reason: 'a corrupt index must not crash or lose the app');
    // The corrupt file is preserved for inspection, renamed aside.
    final dirEntries = await store.directory.list().toList();
    final corruptFiles = dirEntries
        .whereType<File>()
        .where((f) => f.path.contains('.corrupt-'))
        .toList();
    expect(corruptFiles, hasLength(1));
    expect(await corruptFiles.single.readAsString(), contains('torn'));

    // The store keeps working: a new install writes a fresh index.
    final file = File(p.join(store.directory.path, 'a.pmtiles'))
      ..writeAsBytesSync([1]);
    await store.recordInstall(
      id: 'pack-a',
      region: 'r',
      file: file,
      size: 1,
      sha256: 'aa' * 32,
      kind: 'pmtiles',
    );
    expect(await store.installedPacks(), hasLength(1));
  });

  test('a structurally invalid packs.json (wrong types) is recovered from',
      () async {
    final temp = _tempDir();
    final store = PackStore(directory: Directory(p.join(temp.path, 'packs')));
    await store.directory.create(recursive: true);
    // Valid JSON, but 'size' is a string where the model wants a number.
    final index = File(p.join(store.directory.path, 'packs.json'));
    await index.writeAsString(jsonEncode({
      'format_version': 1,
      'packs': [
        {
          'id': 'pack-a',
          'region': 'r',
          'path': '/etc/passwd',
          'size': 'three',
          'sha256': 'aa' * 32,
          'installed_at': '2026-12-08T00:00:00Z',
          'built_at': '',
          'kind': 'pmtiles',
        }
      ],
    }));
    expect(await store.installedPacks(), isEmpty);
  });

  test('sqlite3 is available with rtree support for catalog tests', () {
    final db = sqlite3.openInMemory();
    db.execute(
        'CREATE VIRTUAL TABLE route_rtree USING rtree(id, min_lat, max_lat, min_lon, max_lon)');
    db.close();
  });
}
