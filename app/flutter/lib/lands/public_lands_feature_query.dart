/// Querying `public-lands` layer features under a map point.
///
/// The real implementation reads rendered features from MapLibre
/// (`queryRenderedFeatures`); the interface keeps the sheet testable with a
/// fake query and keeps the lands UI independent of the map engine.
///
/// If the `public-lands` pack is not installed, the layer does not exist and
/// the query returns no features — callers must tell the user plainly that
/// the pack is missing instead of showing an empty sheet (§3.4 honesty
/// rule).
library;

import 'land_regulations.dart';

/// A rendered map feature under a tap.
class RenderedLandFeature {
  const RenderedLandFeature({required this.properties});

  /// Feature properties from the `public-lands` layer.
  final Map<String, Object?> properties;

  PublicLandFeature? toPublicLandFeature() =>
      PublicLandFeature.fromProperties(properties);
}

/// Queries rendered `public-lands` features at a screen or geographic point.
abstract interface class PublicLandsFeatureQuery {
  /// Returns features under the given geographic point (lat/lon degrees),
  /// or an empty list when none are rendered there (which includes the
  /// layer not being loaded because its pack is not installed).
  Future<List<RenderedLandFeature>> featuresAt({
    required double lat,
    required double lon,
  });

  /// Whether the `public-lands` layer is currently rendered (i.e. its pack
  /// is installed and the style includes the layer).
  bool get isLayerLoaded;
}

/// A query that always reports the layer as missing — used when the
/// `public-lands` pack is not installed, so the sheet can say so plainly.
class LayerNotInstalledFeatureQuery implements PublicLandsFeatureQuery {
  const LayerNotInstalledFeatureQuery({required this.reason});

  final String reason;

  @override
  Future<List<RenderedLandFeature>> featuresAt({
    required double lat,
    required double lon,
  }) async =>
      const [];

  @override
  bool get isLayerLoaded => false;
}
