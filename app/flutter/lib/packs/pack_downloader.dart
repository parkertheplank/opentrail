/// Resumable pack downloader.
///
/// Downloads a pack file from a list of mirror URLs with:
///
/// - **Atomic staging**: bytes are written to a `<final-name>.part` temp file
///   in the destination directory, and the temp file is renamed over the
///   final path only after SHA-256 verification succeeds. An interrupted or
///   corrupt download therefore never leaves a file that looks complete
///   (§10: partial/corrupt downloads).
/// - **Resumption**: an existing, shorter `.part` file is continued with an
///   HTTP `Range` request. A server that ignores `Range` is detected via the
///   200-vs-206 response code and the download restarts from zero.
/// - **Mirror failover**: on network errors the next mirror is tried;
///   resumable progress survives between mirrors because the same temp file
///   is appended from any mirror.
/// - **Verification gate**: the file is only renamed into place after
///   `verifyPackFile` passes against the manifest SHA-256.
library;

import 'dart:async';
import 'dart:io';

import 'pack_verifier.dart';

/// Progress of a running pack download.
class PackDownloadProgress {
  const PackDownloadProgress({
    required this.bytesDownloaded,
    required this.totalBytes,
    this.done = false,
  });

  /// Bytes downloaded so far (including bytes resumed from a prior run).
  final int bytesDownloaded;

  /// Expected total size from the manifest entry.
  final int totalBytes;

  /// True when the pack is fully downloaded and verified.
  final bool done;

  double get fraction =>
      totalBytes <= 0 ? 0 : (bytesDownloaded / totalBytes).clamp(0.0, 1.0);
}

/// Failures raised by the downloader.
class PackDownloadException implements Exception {
  PackDownloadException(this.message);

  final String message;

  @override
  String toString() => 'PackDownloadException: $message';
}

/// Cancellation signal handed to [PackDownloader.download].
///
/// The downloader polls [isCancelled] between reads and deletes the temp
/// file on cancellation so no partial state is left behind.
class PackDownloadCancel {
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  void cancel() => _cancelled = true;
}

/// Downloads and verifies pack files.
class PackDownloader {
  PackDownloader({
    this.httpGetWithTimeout,
  });

  /// Optional injection point for tests; when null, an internal
  /// [HttpClient] is created and closed per download.
  final Future<HttpClientResponse> Function(
      Uri url, Map<String, String> headers)? httpGetWithTimeout;

  HttpClient? _client;

  HttpClient _ensureClient() {
    final existing = _client;
    if (existing != null) return existing;
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    _client = client;
    return client;
  }

  /// Downloads [entry.filename] into [destinationDirectory] and verifies it
  /// against [entry.sha256], renaming the temp file over the final path only
  /// after verification succeeds.
  ///
  /// [verify] must come from an authenticated manifest (the caller is
  /// responsible for having run [ManifestSignatureVerifier] first — see
  /// [PackService.downloadPack], which refuses to start without one).
  ///
  /// Throws [PackDownloadException] when every mirror fails or the download
  /// cannot be completed; throws [PackVerificationException] when the bytes
  /// do not match the manifest checksum. In every failure case the final
  /// path is left untouched.
  Future<File> download({
    required Uri Function(String mirrorBaseUrl) urlFor,
    required List<String> mirrorBaseUrls,
    required String filename,
    required int totalBytes,
    required String sha256,
    required Directory destinationDirectory,
    PackDownloadCancel? cancel,
    void Function(PackDownloadProgress progress)? onProgress,
  }) async {
    if (mirrorBaseUrls.isEmpty) {
      throw PackDownloadException('no mirror URLs for $filename');
    }
    await destinationDirectory.create(recursive: true);
    final tempFile = File(
        '${destinationDirectory.path}${Platform.pathSeparator}$filename.part');
    final finalFile =
        File('${destinationDirectory.path}${Platform.pathSeparator}$filename');

    await _cleanupStalePartial(tempFile, finalFile, totalBytes, sha256);

    Object? lastError;
    try {
      for (final mirror in mirrorBaseUrls) {
        final url = urlFor(mirror);
        try {
          await _downloadFrom(
            url,
            tempFile,
            finalFile,
            totalBytes,
            sha256,
            cancel,
            onProgress,
          );
          return finalFile;
        } on PackVerificationException catch (e) {
          // The bytes are wrong, not the network: never resume from a
          // corrupt prefix (it could never hash to the expected value),
          // delete the temp file, and rethrow so the caller sees the
          // integrity failure instead of silently hammering mirrors.
          await _deleteQuietly(tempFile);
          throw PackDownloadException(
              'download of $filename rejected: ${e.message}');
        } catch (e) {
          lastError = e;
          // Keep the partial temp file; the next mirror resumes from it.
        }
      }
      await _deleteQuietly(tempFile);
      throw PackDownloadException(
          'download of $filename failed from all mirrors: $lastError');
    } finally {
      // Close the client regardless of outcome; every response was fully
      // consumed or abandoned, so nothing is left half-read.
      _client?.close(force: true);
      _client = null;
    }
  }

  /// Discards a `.part` file that is already at least the full expected size
  /// (a corrupt/stale leftover can never be validly resumed).
  Future<void> _cleanupStalePartial(
    File tempFile,
    File finalFile,
    int totalBytes,
    String sha256,
  ) async {
    if (await finalFile.exists()) {
      // A previous completed download exists; it will be verified below, so
      // drop any stale temp alongside it.
      await _deleteQuietly(tempFile);
      return;
    }
    if (await tempFile.exists()) {
      final length = await tempFile.length();
      if (totalBytes > 0 && length > totalBytes) {
        await _deleteQuietly(tempFile);
      }
    }
  }

  Future<void> _downloadFrom(
    Uri url,
    File tempFile,
    File finalFile,
    int totalBytes,
    String sha256,
    PackDownloadCancel? cancel,
    void Function(PackDownloadProgress)? onProgress,
  ) async {
    var startByte = 0;
    if (await tempFile.exists()) {
      startByte = await tempFile.length();
    }
    if (cancel != null && cancel.isCancelled) {
      throw PackDownloadException('cancelled before start');
    }

    final headers = <String, String>{};
    if (startByte > 0) {
      headers['Range'] = 'bytes=$startByte-';
    }

    HttpClientResponse response;
    final hook = httpGetWithTimeout;
    if (hook != null) {
      response = await hook(url, headers);
    } else {
      final client = _ensureClient();
      final request = await client.getUrl(url);
      headers.forEach(request.headers.set);
      response = await request.close();
    }
    try {
      // A compliant server answers 206 Partial Content for a Range request.
      // 200 means it ignored Range and is sending the whole body from zero.
      if (startByte > 0 && response.statusCode == 200) {
        startByte = 0;
        await _deleteQuietly(tempFile);
      } else if (startByte > 0 && response.statusCode != 206) {
        throw PackDownloadException(
            'mirror $url returned ${response.statusCode} for Range request');
      } else if (startByte == 0 && response.statusCode != 200) {
        throw PackDownloadException(
            'mirror $url returned ${response.statusCode}');
      }

      IOSink sink = tempFile.openWrite(
        mode: startByte > 0 ? FileMode.append : FileMode.writeOnly,
      );
      try {
        var received = 0;
        await for (final chunk in response) {
          if (cancel != null && cancel.isCancelled) {
            await sink.flush();
            await sink.close();
            await _deleteQuietly(tempFile);
            throw PackDownloadException('cancelled');
          }
          if (totalBytes > 0 &&
              startByte + received + chunk.length > totalBytes) {
            throw PackDownloadException(
                'mirror $url sends more bytes than the manifest declares');
          }
          received += chunk.length;
          sink.add(chunk);
          onProgress?.call(PackDownloadProgress(
            bytesDownloaded: startByte + received,
            totalBytes: totalBytes,
          ));
        }
        await sink.flush();
        await sink.close();

        // Verify before renaming: only a verified file may look complete.
        await verifyPackFile(tempFile, sha256);
        onProgress?.call(PackDownloadProgress(
          bytesDownloaded: totalBytes,
          totalBytes: totalBytes,
          done: true,
        ));
        await tempFile.rename(finalFile.path);
      } finally {
        // If an exception path left the sink open, close it best-effort.
        await sink.close().catchError((Object _) {});
      }
    } finally {
      // The response stream is either fully consumed (success) or its
      // subscription was cancelled by the await-for (error path); the
      // client is force-closed by download(), which discards any
      // half-read socket. Nothing further to drain here.
    }
  }

  Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } on FileSystemException {
      // Best effort.
    }
  }
}
