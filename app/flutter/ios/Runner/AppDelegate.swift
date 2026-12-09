import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private let backupChannelName = "dev.opentrail.app/backup"

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    registerBackupExclusionChannel(engineBridge.pluginRegistry)
  }

  // Excludes pack and saved-route files from iCloud backup: they are
  // re-downloadable, device-local data and must never leave the device.
  // The Dart side calls this for everything it creates under the documents
  // directory; see lib/support/backup_exclusion.dart.
  private func registerBackupExclusionChannel(_ registry: FlutterPluginRegistry) {
    let registrar = registry.registrar(forPlugin: "OpenTrailBackupExclusion")
    let channel = FlutterMethodChannel(
      name: backupChannelName, binaryMessenger: registrar.messenger())
    channel.setMethodCallHandler { call, result in
      guard call.method == "excludeFromBackup",
        let args = call.arguments as? [String: Any],
        let path = args["path"] as? String
      else {
        result(FlutterMethodNotImplemented)
        return
      }
      excludeFromBackup(path: path, result: result)
    }
  }
}

// Sets NSURLIsExcludedFromBackupKey on the file or directory at `path`.
private func excludeFromBackup(path: String, result: @escaping FlutterResult) {
  do {
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
      // Nothing to exclude yet; the Dart side retries once the path exists.
      result(nil)
      return
    }
    let url = URL(fileURLWithPath: path, isDirectory: isDirectory.boolValue)
    try url.setResourceValue(true, forKey: .isExcludedFromBackupKey)
    result(nil)
  } catch {
    result(
      FlutterError(
        code: "EXCLUDE_BACKUP_FAILED", message: error.localizedDescription, details: nil))
  }
}
