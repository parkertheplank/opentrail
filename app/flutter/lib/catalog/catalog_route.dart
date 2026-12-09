/// Trail catalog models and the catalog geometry decoder.
///
/// The offline trail catalog (`catalog.sqlite`) is built by the Phase 1
/// pipeline (§3.3). The `geometry` column is a little-endian binary blob:
/// a `u32` point count followed by `f64 lat, f64 lon` pairs.
library;

import 'dart:convert';
import 'dart:typed_data';

/// One trail route from the offline catalog.
class CatalogRoute {
  const CatalogRoute({
    required this.id,
    required this.osmId,
    required this.name,
    required this.ref,
    required this.distanceM,
    required this.isLoop,
    required this.minLat,
    required this.maxLat,
    required this.minLon,
    required this.maxLon,
    required this.tags,
    required this.points,
  });

  final int id;
  final int osmId;
  final String name;
  final String ref;

  /// Route distance in meters (may be 0 when the pipeline could not compute
  /// it; the UI shows "—" honestly in that case).
  final double distanceM;
  final bool isLoop;

  final double minLat;
  final double maxLat;
  final double minLon;
  final double maxLon;

  /// Route tags from `tags_json`.
  final Map<String, String> tags;

  /// Decoded geometry, alternating lat/lon degrees.
  final List<double> points;

  String get displayName =>
      name.isNotEmpty ? name : (ref.isNotEmpty ? ref : 'Unnamed route');
}

/// Parses `tags_json` from the catalog.
Map<String, String> parseTagsJson(String? tagsJson) {
  if (tagsJson == null || tagsJson.isEmpty) return const {};
  final decoded = jsonDecode(tagsJson);
  if (decoded is! Map<String, Object?>) return const {};
  return {
    for (final e in decoded.entries)
      if (e.value != null) e.key: e.value!.toString(),
  };
}

/// Decodes the `geometry` blob: little-endian `u32` count, then `f64 lat,
/// f64 lon` pairs.
///
/// Throws [FormatException] on truncated or malformed input; the catalog is
/// a pipeline artifact and a corrupt geometry must not silently truncate.
List<double> decodeGeometry(Uint8List blob) {
  if (blob.length < 4) {
    throw const FormatException('geometry blob shorter than the point count');
  }
  final bytes = ByteData.sublistView(blob);
  final count = bytes.getUint32(0, Endian.little);
  final expectedBytes = 4 + count * 16;
  if (blob.length < expectedBytes) {
    throw FormatException(
        'geometry blob truncated: $count points need $expectedBytes bytes, '
        'got ${blob.length}');
  }
  final points = <double>[];
  var offset = 4;
  for (var i = 0; i < count; i++) {
    final lat = bytes.getFloat64(offset, Endian.little);
    final lon = bytes.getFloat64(offset + 8, Endian.little);
    points.add(lat);
    points.add(lon);
    offset += 16;
  }
  return points;
}

/// Encodes geometry in the catalog format (used by tests and any future
/// importer writing to a catalog file).
Uint8List encodeGeometry(List<double> latLonPoints) {
  final count = latLonPoints.length ~/ 2;
  final bytes = ByteData(4 + count * 16);
  bytes.setUint32(0, count, Endian.little);
  var offset = 4;
  for (var i = 0; i < count; i++) {
    bytes.setFloat64(offset, latLonPoints[i * 2], Endian.little);
    bytes.setFloat64(offset + 8, latLonPoints[i * 2 + 1], Endian.little);
    offset += 16;
  }
  return bytes.buffer.asUint8List();
}

/// Formats meters as a human-readable km / mi pair for the UI.
String formatDistance(double meters) {
  if (meters <= 0) return '—';
  final km = meters / 1000;
  final mi = meters / 1609.344;
  final kmText = km >= 100 ? km.round().toString() : km.toStringAsFixed(1);
  final miText = mi >= 100 ? mi.round().toString() : mi.toStringAsFixed(1);
  return '$kmText km · $miText mi';
}
