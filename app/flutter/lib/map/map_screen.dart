import 'package:flutter/material.dart';
import 'package:maplibre_gl/maplibre_gl.dart';

import '../main.dart' show OfflineFirstBanner;

/// Basemap styles for the style switcher.
///
/// In Phase 0 only the MapLibre demo style is a live URL; the others are
/// honest placeholders for the Phase 1 pack pipeline (our own PMTiles for
/// vector topo, USGS 3DEP-backed USGS Topo, legally-cacheable NAIP satellite,
/// and the public-lands overlay from PAD-US/BLM/USFS).
class MapStyleOption {
  const MapStyleOption({
    required this.label,
    required this.styleUrl,
    this.available = false,
  });

  final String label;
  final String? styleUrl;
  final bool available;
}

const List<MapStyleOption> kMapStyles = [
  MapStyleOption(
    label: 'Topo Vector',
    styleUrl: 'https://demotiles.maplibre.org/style.json',
    available: true,
  ),
  MapStyleOption(label: 'USGS Topo', styleUrl: null),
  MapStyleOption(label: 'NAIP Satellite', styleUrl: null),
  MapStyleOption(label: 'Public Lands', styleUrl: null),
];

/// Offline pack readiness placeholder. Phase 1 replaces this with the signed
/// manifest + SHA-256 "Verify Offline Readiness" check from `opentrail-core`.
class OfflinePackBadge extends StatelessWidget {
  const OfflinePackBadge({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: colors.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.cloud_off, size: 14, color: colors.primary),
          const SizedBox(width: 4),
          Text('Packs: not downloaded', style: theme.textTheme.labelSmall),
        ],
      ),
    );
  }
}

/// The main map screen: MapLibre view with a basemap style switcher,
/// offline-readiness badge, and a permanent honesty footer.
class MapScreen extends StatefulWidget {
  const MapScreen({super.key});

  @override
  State<MapScreen> createState() => _MapScreenState();
}

class _MapScreenState extends State<MapScreen> {
  MaplibreMapController? _controller;
  int _styleIndex = 0;

  static const CameraPosition _kInitialCamera = CameraPosition(
    target: LatLng(40.015, -105.2705),
    zoom: 11,
  );

  void _onStyleSelected(int index) {
    final option = kMapStyles[index];
    if (!option.available) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('${option.label} pack ships with the Phase 1 pipeline'),
          duration: const Duration(seconds: 2),
        ),
      );
      return;
    }
    setState(() => _styleIndex = index);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      body: Stack(
        children: [
          MaplibreMap(
            styleString: kMapStyles[_styleIndex].styleUrl,
            initialCameraPosition: _kInitialCamera,
            onMapCreated: (controller) => _controller = controller,
            myLocationEnabled: false,
          ),
          SafeArea(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                  child: Row(
                    children: [
                      const OfflineFirstBanner(),
                      const Spacer(),
                      const OfflinePackBadge(),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (var i = 0; i < kMapStyles.length; i++)
                          Padding(
                            padding: const EdgeInsets.only(right: 8),
                            child: ChoiceChip(
                              label: Text(kMapStyles[i].label),
                              selected: _styleIndex == i,
                              onSelected: (_) => _onStyleSelected(i),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          Align(
            alignment: Alignment.bottomCenter,
            child: Container(
              width: double.infinity,
              color: theme.colorScheme.surface.withValues(alpha: 0.92),
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'OpenTrail is an aid, not an authority. Verify closures, '
                    'fire restrictions, and rules with the land agency before you go.',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodySmall,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '© OpenStreetMap contributors · MapLibre · data & licenses in-app',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.labelSmall
                        ?.copyWith(fontStyle: FontStyle.italic),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
