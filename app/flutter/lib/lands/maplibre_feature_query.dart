/// MapLibre implementation of [PublicLandsFeatureQuery].
///
/// Reads rendered features from the `public-lands` layer at the tapped
/// point via `MapLibreMapController.queryRenderedFeatures`.
///
/// Whether the layer is rendered at all is decided by the app, not queried:
/// the layer only exists in a style when the `public-lands` pack is
/// installed and the overlay style is selected. The map screen owns that
/// state and passes it in, so the sheet can never mistake "pack missing"
/// for "nothing here".
library;

import 'dart:math' as math;

import 'package:maplibre_gl/maplibre_gl.dart';

import 'public_lands_feature_query.dart';

/// The map layer id for public-land boundaries.
const String kPublicLandsLayerId = 'public-lands';

/// Queries rendered `public-lands` features through the map controller.
class MapLibrePublicLandsFeatureQuery implements PublicLandsFeatureQuery {
  MapLibrePublicLandsFeatureQuery({
    required this.controller,
    required bool Function() isLayerLoaded,
  }) : _isLayerLoaded = isLayerLoaded;

  final MapLibreMapController controller;

  /// Whether the `public-lands` layer is currently rendered (its pack
  /// installed and overlay style selected). Evaluated per lookup so a pack
  /// installation or style change is picked up immediately.
  final bool Function() _isLayerLoaded;

  @override
  bool get isLayerLoaded => _isLayerLoaded();

  @override
  Future<List<RenderedLandFeature>> featuresAt({
    required double lat,
    required double lon,
  }) async {
    final screen = await controller.toScreenLocation(LatLng(lat, lon));
    final rendered = await controller.queryRenderedFeatures(
      math.Point<double>(screen.x.toDouble(), screen.y.toDouble()),
      [kPublicLandsLayerId],
      null,
    );
    return [
      for (final feature in rendered)
        RenderedLandFeature(properties: _propertiesOf(feature)),
    ];
  }
}

Map<String, Object?> _propertiesOf(Object? feature) {
  if (feature is Map) {
    final properties = feature['properties'];
    if (properties is Map<String, Object?>) return properties;
    if (properties is Map) {
      return {
        for (final e in properties.entries)
          if (e.key is String) e.key as String: e.value,
      };
    }
  }
  return const {};
}
