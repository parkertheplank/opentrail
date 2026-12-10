/// Tests for the developer http-mirror gate (`enforceMirrorSchemeGate` and
/// the private-network host check behind it).
///
/// The gate is build-time (`--dart-define=OPENTRAIL_DEV_HTTP_MIRRORS=true`,
/// see `app/flutter/README.md`); the tests inject the flag directly so both
/// branches are covered regardless of how this test run was compiled.
/// Signature and checksum verification are untouched by the flag and are
/// covered by the pack downloader and Rust-core tests.
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:opentrail/packs/pack_downloader.dart';
import 'package:opentrail/packs/pack_service.dart';

void main() {
  group('isPrivateNetworkHttpMirror', () {
    test('accepts loopback and RFC 1918 http hosts', () {
      expect(isPrivateNetworkHttpMirror(Uri.parse('http://localhost:8000')),
          isTrue);
      expect(isPrivateNetworkHttpMirror(Uri.parse('http://127.0.0.1:8000')),
          isTrue);
      expect(
          isPrivateNetworkHttpMirror(Uri.parse('http://10.0.2.2:8000')), isTrue,
          reason: 'the Android emulator host alias is inside 10/8');
      expect(isPrivateNetworkHttpMirror(Uri.parse('http://192.168.1.20:8000')),
          isTrue);
      expect(
          isPrivateNetworkHttpMirror(Uri.parse('http://10.20.30.40')), isTrue);
      expect(
          isPrivateNetworkHttpMirror(Uri.parse('http://172.16.5.5')), isTrue);
      expect(
          isPrivateNetworkHttpMirror(Uri.parse('http://172.31.255.1')), isTrue);
    });

    test('rejects public hosts, wrong schemes and malformed input', () {
      expect(isPrivateNetworkHttpMirror(Uri.parse('https://localhost:8000')),
          isFalse,
          reason: 'only plain http is relaxed');
      expect(
          isPrivateNetworkHttpMirror(Uri.parse('http://example.com')), isFalse);
      expect(
          isPrivateNetworkHttpMirror(Uri.parse('http://172.32.0.1')), isFalse);
      expect(
          isPrivateNetworkHttpMirror(Uri.parse('http://172.15.0.1')), isFalse);
      expect(isPrivateNetworkHttpMirror(Uri.parse('http://11.0.0.1')), isFalse);
      expect(
          isPrivateNetworkHttpMirror(Uri.parse('http://192.169.0.1')), isFalse);
      expect(isPrivateNetworkHttpMirror(Uri.parse('http://192.168.1.999')),
          isFalse);
      expect(isPrivateNetworkHttpMirror(Uri.parse('http://somename.local/')),
          isFalse,
          reason: 'only literal hosts are checked, never DNS names');
      expect(isPrivateNetworkHttpMirror(Uri.parse('http://')), isFalse);
    });
  });

  group('enforceMirrorSchemeGate', () {
    void expectRejected(
      List<String> mirrors, {
      required bool allowDevHttpMirrors,
    }) {
      expect(
        () => enforceMirrorSchemeGate(
          mirrors,
          allowDevHttpMirrors: allowDevHttpMirrors,
          filename: 'base.pmtiles',
        ),
        throwsA(isA<PackDownloadException>()),
      );
    }

    test('https mirrors always pass', () {
      enforceMirrorSchemeGate(['https://mirror.example'],
          allowDevHttpMirrors: false, filename: 'base.pmtiles');
    });

    test('http mirrors are refused without the dev flag', () {
      expectRejected(['http://192.168.1.20:8000'], allowDevHttpMirrors: false);
      expectRejected(['http://10.0.2.2:8000'], allowDevHttpMirrors: false);
      expectRejected(['http://localhost:8000'], allowDevHttpMirrors: false);
    });

    test('dev flag allows plain http only on private-network hosts', () {
      enforceMirrorSchemeGate(
        [
          'http://192.168.1.20:8000',
          'http://10.0.2.2:8000',
          'http://127.0.0.1:9000',
          'http://localhost:9000',
          'http://172.31.255.1'
        ],
        allowDevHttpMirrors: true,
        filename: 'base.pmtiles',
      );
      // Public hosts stay refused even with the flag.
      expectRejected(['http://example.com'], allowDevHttpMirrors: true);
      expectRejected(['http://172.32.0.1'], allowDevHttpMirrors: true);
    });

    test('mixed lists fail closed on the first violating mirror', () {
      expectRejected(
        ['https://mirror.example', 'http://example.com'],
        allowDevHttpMirrors: true,
      );
    });
  });
}
