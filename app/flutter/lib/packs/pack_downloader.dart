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
///   200-vs-206 response code and the download restarts from zero; a server
///   that answers `206` with the wrong range is detected via `Content-Range`
///   and the download also restarts from zero.
/// - **`.part` retention**: the temp file is kept on network errors and on
///   cancellation so an interrupted download can be resumed by the next
///   attempt. It is deleted only when the bytes are provably wrong (hash
///   mismatch) or when the server ignored the Range request, because in
///   those cases the prefix can never hash to the expected value.
/// - **Mirror failover**: on network errors *and* on hash mismatches the
///   next mirror is tried, so one bad mirror cannot block the others. A
///   resumable prefix survives between mirrors because the same temp file
///   is appended from any mirror.
/// - **Timeouts**: the HTTP request must start responding within
///   [requestTimeout] and must keep sending chunks at least every
///   [chunkTimeout], so a server that stalls mid-body cannot leave the
///   download pending forever; cancellation interrupts a stall as well.
/// - **Size gate**: the mirror may not send more bytes than the manifest
///   declares.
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
/// The downloader polls [isCancelled] between reads and keeps the `.part`
/// temp file on cancellation so the next attempt resumes from the bytes
/// that already arrived.
class PackDownloadCancel {
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  void cancel() => _cancelled = true;
}

/// How long opening a response may take before the attempt is abandoned.
const Duration kPackRequestTimeout = Duration(seconds: 30);

/// How long the server may stay silent between body chunks.
const Duration kPackChunkTimeout = Duration(seconds: 60);

/// Downloads and verifies pack files.
class PackDownloader {
  PackDownloader({
    this.httpGetWithTimeout,
    this.requestTimeout = kPackRequestTimeout,
    this.chunkTimeout = kPackChunkTimeout,
  });

  /// Optional injection point for tests; when null, a fresh [HttpClient]
  /// is created and closed per [download] call.
  final Future<HttpClientResponse> Function(
      Uri url, Map<String, String> headers)? httpGetWithTimeout;

  /// Timeout on opening a response (request to first response headers).
  final Duration requestTimeout;

  /// Maximum silence between body chunks; a server stalling longer fails
  /// the attempt, which then tries the next mirror (or fails the download).
  final Duration chunkTimeout;

  /// Downloads [filename] into [destinationDirectory] and verifies it
  /// against [sha256], renaming the temp file over the final path only
  /// after verification succeeds.
  ///
  /// Every call creates its own [HttpClient] (unless [httpGetWithTimeout]
  /// is injected), so concurrent downloads on one downloader never share —
  /// and never force-close each other's — connections.
  ///
  /// [sha256] and [totalBytes] must come from a verified manifest (the
  /// caller is responsible for having run [ManifestSignatureVerifier]
  /// first — see [PackService.downloadPack], which only accepts entries
  /// obtained from a signed manifest).
  ///
  /// Throws [PackDownloadException] when every mirror fails or the download
  /// cannot be completed. In every failure case the final path is left
  /// untouched; the `.part` file is kept unless the bytes are known-bad.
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
    if (totalBytes <= 0) {
      // A non-positive declared size is rejected at manifest parse time
      // too; this guards direct downloader callers.
      throw PackDownloadException(
          'manifest declares no positive size for $filename '
          '(size_bytes: $totalBytes)');
    }
    await destinationDirectory.create(recursive: true);
    final tempFile = File(
        '${destinationDirectory.path}${Platform.pathSeparator}$filename.part');
    final finalFile =
        File('${destinationDirectory.path}${Platform.pathSeparator}$filename');

    await _cleanupStalePartial(tempFile, finalFile, totalBytes);

    // One client per download call: concurrent downloads each get their
    // own connection pool, and closing ours cannot interrupt anyone else's.
    final client = httpGetWithTimeout == null
        ? (HttpClient()..connectionTimeout = const Duration(seconds: 15))
        : null;
    try {
      Object? lastError;
      PackVerificationException? integrityError;
      for (final mirror in mirrorBaseUrls) {
        if (cancel != null && cancel.isCancelled) {
          // Keep the .part file so a later attempt can resume.
          throw PackDownloadException('cancelled');
        }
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
            client,
          );
          return finalFile;
        } on PackVerificationException catch (e) {
          // The bytes are wrong, not the network: a corrupt prefix could
          // never hash to the expected value, so discard it and try the
          // next mirror instead of blocking it behind this one.
          await _deleteQuietly(tempFile);
          integrityError = e;
        } catch (e) {
          lastError = e;
          // Keep the partial temp file; the next mirror resumes from it.
        }
      }
      if (integrityError != null) {
        throw PackDownloadException(
            'download of $filename rejected: ${integrityError.message}'
            '${lastError != null ? ' (also failed: $lastError)' : ''}');
      }
      throw PackDownloadException(
          'download of $filename failed from all mirrors: $lastError');
    } finally {
      client?.close(force: true);
    }
  }

  /// Discards a `.part` file that is already at or beyond the full expected
  /// size (a corrupt/stale leftover can never be validly resumed).
  Future<void> _cleanupStalePartial(
    File tempFile,
    File finalFile,
    int totalBytes,
  ) async {
    if (await finalFile.exists()) {
      // A previous completed download exists; it will be verified below, so
      // drop any stale temp alongside it.
      await _deleteQuietly(tempFile);
      return;
    }
    if (await tempFile.exists()) {
      final length = await tempFile.length();
      if (totalBytes > 0 && length >= totalBytes) {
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
    HttpClient? client,
  ) async {
    var startByte = 0;
    if (await tempFile.exists()) {
      startByte = await tempFile.length();
    }
    if (cancel != null && cancel.isCancelled) {
      throw PackDownloadException('cancelled before start');
    }

    // A 206 answer must resume exactly where the temp file ends; a server
    // that sends the wrong range restarts the attempt from zero once.
    var restartedFromZero = false;
    late HttpClientResponse response;
    while (true) {
      final headers = <String, String>{};
      if (startByte > 0) {
        headers['Range'] = 'bytes=$startByte-';
      }

      final hook = httpGetWithTimeout;
      if (hook != null) {
        response = await hook(url, headers).timeout(requestTimeout,
            onTimeout: () => throw PackDownloadException(
                'mirror $url did not respond within ${requestTimeout.inSeconds}s'));
      } else {
        final request = await client!.getUrl(url);
        headers.forEach(request.headers.set);
        response = await request.close().timeout(requestTimeout,
            onTimeout: () => throw PackDownloadException(
                'mirror $url did not respond within ${requestTimeout.inSeconds}s'));
      }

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

      if (startByte > 0 && response.statusCode == 206) {
        final contentRange = _parseContentRange(
            response.headers.value(HttpHeaders.contentRangeHeader));
        if (contentRange == null || contentRange != startByte) {
          if (restartedFromZero) {
            throw PackDownloadException(
                'mirror $url keeps sending the wrong Content-Range');
          }
          restartedFromZero = true;
          startByte = 0;
          await _deleteQuietly(tempFile);
          // Discard the wrongly-ranged body before issuing the fresh
          // request from zero.
          await _drainQuietly(response);
          continue;
        }
      }
      break;
    }

    final guarded = _guardAgainstStalls(response, url, cancel);
    IOSink sink = tempFile.openWrite(
      mode: startByte > 0 ? FileMode.append : FileMode.writeOnly,
    );
    try {
      var received = 0;
      await for (final chunk in guarded) {
        if (cancel != null && cancel.isCancelled) {
          // Flush what arrived, keep the .part for a later resume, and stop.
          await sink.flush();
          await sink.close();
          throw PackDownloadException('cancelled');
        }
        if (startByte + received + chunk.length > totalBytes) {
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

      // The server must not send fewer bytes than the manifest declares
      // either; verifyPackFile catches that via the size of the temp file
      // (the hash of a short body cannot match, but report it clearly).
      final downloaded = startByte + received;
      if (downloaded != totalBytes) {
        throw PackDownloadException(
            'mirror $url sent $downloaded of $totalBytes bytes');
      }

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
  }

  /// Wraps the response body so that any [chunkTimeout] of silence raises
  /// an error (cancellation interrupts a stall immediately on the next
  /// timer tick) instead of leaving the download pending forever.
  Stream<List<int>> _guardAgainstStalls(
    HttpClientResponse response,
    Uri url,
    PackDownloadCancel? cancel,
  ) {
    late StreamController<List<int>> out;
    late Timer timer;
    late StreamSubscription<List<int>> sub;
    void arm() {
      timer = Timer(chunkTimeout, () async {
        timer.cancel();
        final stalled =
            'mirror $url stalled for over ${chunkTimeout.inSeconds}s';
        await sub.cancel().catchError((Object _) {});
        if (cancel != null && cancel.isCancelled) {
          out.addError(PackDownloadException('cancelled during stall'));
        } else {
          out.addError(PackDownloadException(stalled));
        }
        out.close();
      });
    }

    out = StreamController<List<int>>(
      onListen: () {
        arm();
        sub = response.listen(
          (chunk) {
            timer.cancel();
            arm();
            out.add(chunk);
          },
          onError: (Object e) {
            timer.cancel();
            out.addError(e);
          },
          onDone: () {
            timer.cancel();
            out.close();
          },
        );
      },
      onPause: () => sub.pause(),
      onResume: () => sub.resume(),
      onCancel: () {
        timer.cancel();
        return sub.cancel();
      },
    );
    return out.stream;
  }

  /// Start offset of a `Content-Range: bytes <start>-<end>/<total>` header,
  /// or null when the header is absent or malformed.
  int? _parseContentRange(String? header) {
    if (header == null) return null;
    final match =
        RegExp(r'^bytes\s+(\d+)-(\d+)/(\d+|\*)$').firstMatch(header.trim());
    if (match == null) return null;
    return int.tryParse(match.group(1)!);
  }

  Future<void> _drainQuietly(HttpClientResponse response) async {
    try {
      await response.drain<void>().timeout(const Duration(seconds: 5));
    } catch (_) {
      // Best effort; the per-download client is force-closed afterwards.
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
