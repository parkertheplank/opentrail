/// App-scoped pack and storage context.
///
/// Wires the platform directories (documents) to the pack store, the saved
/// routes store, and the pack service. Production code creates one via
/// [AppPackContext.load] at startup and injects it into the map screen;
/// tests construct one over a temporary directory instead, so no platform
/// channels are needed.
library;

import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../catalog/saved_routes_repository.dart';
import 'manifest_signature_verifier.dart';
import 'pack_service.dart';
import 'pack_store.dart';
import 'rust_manifest_signature_verifier.dart';

/// Lazily-created application storage context.
class AppPackContext {
  AppPackContext({
    required this.packStore,
    required this.destinationDirectory,
    required this.savedRoutes,
    this.signatureVerifier,
  });

  final PackStore packStore;
  final Directory destinationDirectory;
  final SavedRoutesRepository savedRoutes;

  /// The Rust-core FFI manifest signature verifier (loaded at startup).
  /// Null when the native library failed to load, which makes the pack
  /// download flow refuse to start — fail closed.
  final ManifestSignatureVerifier? signatureVerifier;

  PackService createPackService() => PackService(
        packStore: packStore,
        destinationDirectory: destinationDirectory,
        signatureVerifier: signatureVerifier,
      );

  /// Creates the context over the app documents directory and injects the
  /// Rust-core manifest signature verifier. A failed load injects nothing
  /// (fail closed: downloads stay refused).
  static Future<AppPackContext> load() async {
    final documents = await getApplicationDocumentsDirectory();
    return overDirectory(
      documents,
      signatureVerifier: await RustManifestSignatureVerifier.load(),
    );
  }

  /// Creates the context over [root] (tests pass a temp directory).
  static AppPackContext overDirectory(
    Directory root, {
    ManifestSignatureVerifier? signatureVerifier,
  }) {
    final packsDir = Directory('${root.path}${Platform.pathSeparator}packs');
    return AppPackContext(
      packStore: PackStore(directory: packsDir),
      destinationDirectory: packsDir,
      savedRoutes: FileSavedRoutesRepository(
        file: File('${root.path}${Platform.pathSeparator}saved_routes.json'),
      ),
      signatureVerifier: signatureVerifier,
    );
  }
}
