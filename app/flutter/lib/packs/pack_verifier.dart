/// Pack integrity verification: streaming SHA-256 over the downloaded file,
/// compared against the manifest checksum in constant time.
///
/// SHA-256 of the file contents is checked on every pack, every download
/// (§4.2, §10 of the architecture plan). Streaming keeps memory flat for
/// region packs that can be hundreds of megabytes.
library;

import 'dart:io';

import 'package:crypto/crypto.dart';

/// Failures raised while verifying a downloaded or installed pack.
class PackVerificationException implements Exception {
  PackVerificationException(this.message);

  final String message;

  @override
  String toString() => 'PackVerificationException: $message';
}

/// Computes SHA-256 of a file by streaming it in fixed-size chunks.
///
/// Throws [PackVerificationException] when the file cannot be read.
Future<String> sha256OfFile(File file) async {
  try {
    final digest = await sha256.bind(file.openRead()).first;
    return digest.toString();
  } on FileSystemException catch (e) {
    throw PackVerificationException('cannot read ${file.path}: ${e.message}');
  }
}

/// Compares two lowercase hex SHA-256 digests in constant time.
///
/// Normal implementations bail out at the first differing byte, which leaks
/// how much of the digest matches through timing. That does not matter for
/// raw hash comparison the way it does for MACs, but constant time costs
/// nothing and removes the question entirely.
bool constantTimeHexEquals(String a, String b) {
  final aNorm = a.trim().toLowerCase();
  final bNorm = b.trim().toLowerCase();
  // Compare over the longer length so runtime does not reveal length.
  final maxLen = aNorm.length > bNorm.length ? aNorm.length : bNorm.length;
  var diff = aNorm.length ^ bNorm.length;
  for (var i = 0; i < maxLen; i++) {
    final aByte = i < aNorm.length ? aNorm.codeUnitAt(i) : 0;
    final bByte = i < bNorm.length ? bNorm.codeUnitAt(i) : 0;
    diff |= aByte ^ bByte;
  }
  return diff == 0;
}

/// Verifies [file] against the expected SHA-256 from the manifest.
///
/// Throws [PackVerificationException] on mismatch, unreadable file, or a
/// malformed expected digest.
Future<void> verifyPackFile(File file, String expectedSha256) async {
  final expected = expectedSha256.trim().toLowerCase();
  if (expected.length != 64 || _isHex(expected) == false) {
    throw PackVerificationException(
        'manifest sha256 is not 64 hex chars: "$expectedSha256"');
  }
  final actual = await sha256OfFile(file);
  if (!constantTimeHexEquals(actual, expected)) {
    throw PackVerificationException(
        'sha256 mismatch for ${file.path}: expected $expected, actual $actual');
  }
}

bool _isHex(String s) {
  for (final c in s.codeUnits) {
    final isDigit = c >= 0x30 && c <= 0x39;
    final isLowerHex = c >= 0x61 && c <= 0x66;
    if (!isDigit && !isLowerHex) return false;
  }
  return true;
}
