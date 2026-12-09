/// Excludes app-created documents from iCloud backup on iOS.
///
/// The pack store (`packs/`, including `catalog.sqlite` and the PMTiles
/// files) and `saved_routes.json` are re-downloadable, device-local data;
/// they must never end up in iCloud backups. On iOS the app sets
/// `NSURLIsExcludedFromBackupKey` on each of them through a small
/// MethodChannel handled by `ios/Runner/AppDelegate.swift`.
///
/// On other platforms this is a no-op: Android coverage comes from the
/// backup rules in `android/app/src/main/res/xml/data_extraction_rules.xml`
/// (`allowBackup=false`, everything excluded from cloud backup and device
/// transfer).
library;

import 'dart:io';

import 'package:flutter/services.dart';

/// Channel name shared with the iOS runner.
const MethodChannel _backupChannel =
    MethodChannel('dev.opentrail.app/backup');

/// Marks [path] (a file or directory the app created under its documents
/// directory) as excluded from iCloud backup. Best-effort: failures are
/// ignored because a plugin-missing exception on non-iOS platforms is the
/// normal case, and a missed exclusion must not stop the app from running.
Future<void> excludeFromIcloudBackup(String path) async {
  if (!Platform.isIOS) return;
  try {
    await _backupChannel
        .invokeMethod<void>('excludeFromBackup', {'path': path});
  } on PlatformException {
    // Best effort; the data is still covered by the documented limitation.
  } on MissingPluginException {
    // Not running against the iOS runner (tests, other platforms).
  }
}
