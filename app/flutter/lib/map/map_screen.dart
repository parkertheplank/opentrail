import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../catalog/catalog_route.dart';
import '../catalog/trail_catalog_repository.dart';
import '../catalog/trail_catalog_screen.dart';
import '../lands/land_regulations.dart';
import '../lands/land_regulations_sheet.dart';
import '../lands/maplibre_feature_query.dart';
import '../packs/app_pack_context.dart';
import '../packs/pack_store.dart';
import '../main.dart' show OfflineFirstBanner;

/// Basemap style options for the style switcher.
///
/// Topo Vector uses the MapLibre demo style until our own PMTiles style
/// rendering lands. The public-lands overlay is gated on its pack being
/// installed (the chip stays disabled otherwise — the app never offers a
/// map it cannot honestly render or inspect).
class MapStyleOption {
  const MapStyleOption({
    required this.label,
    required this.styleUrl,
    this.enabled = true,
  });

  final String label;
  final String? styleUrl;

  /// Whether the option is selectable right now (pack installed).
  final bool enabled;
}

/// Offline pack badge state, derived from the real [PackStore].
class PackBadgeState {
  const PackBadgeState({required this.installedCount, this.error});

  final int installedCount;
  final String? error;

  static const PackBadgeState loading = PackBadgeState(installedCount: 0);

  factory PackBadgeState.errorState(String message) =>
      PackBadgeState(installedCount: 0, error: message);

  String get label {
    if (error != null) return 'Packs: unknown';
    if (installedCount == 0) return 'Packs: not downloaded';
    return 'Packs: $installedCount installed';
  }

  IconData get icon {
    if (error != null) return Icons.help_outline;
    if (installedCount == 0) return Icons.cloud_off;
    return Icons.cloud_done;
  }
}

/// Reads the badge state from the pack store.
Future<PackBadgeState> readPackBadgeState(PackStore? store) async {
  if (store == null) return PackBadgeState.errorState('not initialized');
  try {
    final packs = await store.installedPacks();
    return PackBadgeState(installedCount: packs.length);
  } on Exception catch (e) {
    return PackBadgeState.errorState(e.toString());
  }
}

/// Opens the offline trail catalog for the map screen. Production supplies
/// the real repository when the catalog pack is installed; tests inject a
/// factory over a test database.
typedef TrailCatalogRepositoryFactory = Future<TrailCatalogRepository>
    Function();

/// Default production factory: opens the catalog pack installed under the
/// app documents directory, or throws [CatalogException] ("catalog not
/// installed") when it is missing.
Future<TrailCatalogRepository> openInstalledCatalog() async {
  final documents = await getApplicationDocumentsDirectory();
  final file = File(p.join(documents.path, 'packs', 'catalog.sqlite'));
  return TrailCatalogRepository.open(file);
}

/// The main map screen: MapLibre view with a basemap style switcher,
/// offline-readiness badge, trail catalog browsing, and tap-to-inspect
/// public land (§3.4).
class MapScreen extends StatefulWidget {
  const MapScreen({
    super.key,
    this.packContextFuture,
    this.catalogRepositoryFactory,
  });

  /// Resolves the app pack context (pack store, saved routes). Null in
  /// production means "load from platform directories lazily"; tests inject
  /// a completed future over a temp directory.
  final Future<AppPackContext>? packContextFuture;

  /// Opens the offline trail catalog.
  final TrailCatalogRepositoryFactory? catalogRepositoryFactory;

  @override
  State<MapScreen> createState() => _MapScreenState();
}

class _MapScreenState extends State<MapScreen> {
  int _styleIndex = 0;
  AppPackContext? _packContext;
  PackBadgeState _badgeState = PackBadgeState.loading;
  bool _landsPackInstalled = false;
  MapLibreMapController? _mapController;
  List<Line> _activeRouteLines = const [];
  bool _catalogOpen = false;
  final LandRegulationsRepository _landRegulationsRepository =
      LandRegulationsRepository();

  static const CameraPosition _kInitialCamera = CameraPosition(
    target: LatLng(40.015, -105.2705),
    zoom: 11,
  );

  /// Style options with the current pack gating applied.
  List<MapStyleOption> get _styleOptions => [
        const MapStyleOption(
          label: 'Topo Vector',
          styleUrl: 'https://demotiles.maplibre.org/style.json',
        ),
        const MapStyleOption(
          label: 'Public Lands Overlay',
          styleUrl: 'https://demotiles.maplibre.org/style.json',
          enabled: false,
        ).withEnabled(_landsPackInstalled),
      ];

  @override
  void initState() {
    super.initState();
    _loadPackContext();
  }

  Future<void> _loadPackContext() async {
    try {
      final packContext =
          await (widget.packContextFuture ?? AppPackContext.load());
      if (!mounted) return;
      setState(() => _packContext = packContext);
      await _refreshPackState();
    } on Exception catch (e) {
      if (!mounted) return;
      setState(() => _badgeState = PackBadgeState.errorState(e.toString()));
    }
  }

  Future<void> _refreshPackState() async {
    final packContext = _packContext;
    if (packContext == null) return;
    final state = await readPackBadgeState(packContext.packStore);
    if (!mounted) return;
    // The overlay style is only offered when the public-lands pack itself is
    // installed, never because some other pack exists.
    final packs = await packContext.packStore.installedPacks();
    final landsInstalled = packs.any((p) =>
        p.kind == 'pmtiles' &&
        p.path.split(Platform.pathSeparator).last.startsWith('lands'));
    if (!mounted) return;
    setState(() {
      _badgeState = state;
      _landsPackInstalled = landsInstalled;
    });
  }

  void _onStyleSelected(int index) {
    final option = _styleOptions[index];
    if (!option.enabled) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content:
            Text('Public-lands overlay pack is not installed, so this style is '
                'not available yet.'),
        duration: Duration(seconds: 2),
      ));
      return;
    }
    setState(() => _styleIndex = index);
  }

  void _onMapCreated(MapLibreMapController controller) {
    _mapController = controller;
  }

  /// Map tap: inspect public land under the point (§3.4). If no land
  /// feature is under the tap, nothing noisy happens — the sheet only
  /// appears when there is something to say.
  Future<void> _onMapTap(LatLng point) async {
    final packContext = _packContext;
    if (packContext == null) return;
    final query = _mapController == null
        ? null
        : MapLibrePublicLandsFeatureQuery(
            controller: _mapController!,
            isLayerLoaded: () => _landsPackInstalled,
          );
    if (query == null) return;
    final inspector = PublicLandsInspector(
      repository: _landRegulationsRepository,
      featureQuery: query,
    );
    final outcome = await inspector.lookupAtPoint(
      lat: point.latitude,
      lon: point.longitude,
    );
    if (!mounted || !outcome.wasPublicLand) return;
    await LandRegulationsSheet.show(context, outcome: outcome);
  }

  /// Opens the trail catalog sheet for the visible map area.
  ///
  /// When no catalog pack is installed (the factory fails to open one),
  /// a "catalog not installed" message is shown instead of doing nothing.
  Future<void> _openTrailCatalog() async {
    final controller = _mapController;
    final packContext = _packContext;
    if (controller == null || packContext == null || _catalogOpen) return;
    final bounds = await controller.getVisibleRegion();
    if (!mounted) return;
    _catalogOpen = true;
    try {
      final open = widget.catalogRepositoryFactory ?? openInstalledCatalog;
      final repository = await open();
      if (!mounted) return;
      await showModalBottomSheet<void>(
        context: context,
        showDragHandle: true,
        isScrollControlled: true,
        builder: (_) => TrailCatalogSheet(
          controller: TrailCatalogController(
            repository: repository,
            savedRoutes: packContext.savedRoutes,
          ),
          area: CatalogBoundingBox(
            minLat: bounds.southwest.latitude,
            maxLat: bounds.northeast.latitude,
            minLon: bounds.southwest.longitude,
            maxLon: bounds.northeast.longitude,
          ),
          onRouteSelected: _drawRoute,
        ),
      );
    } on CatalogException {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Trail catalog is not installed. Install a regional '
              'pack that includes the catalog to browse trails here.'),
          duration: Duration(seconds: 3),
        ));
      }
    } finally {
      _catalogOpen = false;
    }
  }

  /// Draws the selected route's polylines (one line per separate part),
  /// replacing the previously drawn route's lines so taps do not stack
  /// lines on the map.
  Future<void> _drawRoute(CatalogRoute route) async {
    final controller = _mapController;
    if (controller == null) return;
    final previous = _activeRouteLines;
    final lines = <Line>[];
    for (final polyline in route.polylines) {
      final geometry = [
        for (var i = 0; i + 1 < polyline.length; i += 2)
          LatLng(polyline[i], polyline[i + 1]),
      ];
      if (geometry.length < 2) continue;
      lines.add(await controller.addLine(
        LineOptions(
          geometry: geometry,
          lineColor: const Color(0xFF2E6B34).toHexStringRGB(),
          lineWidth: 4.0,
          lineOpacity: 0.9,
        ),
      ));
    }
    _activeRouteLines = lines;
    for (final old in previous) {
      await controller.removeLine(old);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final options = _styleOptions;
    return Scaffold(
      body: Stack(
        children: [
          MapLibreMap(
            styleString: options[_styleIndex].styleUrl!,
            initialCameraPosition: _kInitialCamera,
            myLocationEnabled: false,
            onMapCreated: _onMapCreated,
            onMapClick: (point, latLng) => _onMapTap(latLng),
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
                      OfflinePackBadge(state: _badgeState),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (var i = 0; i < options.length; i++)
                          Padding(
                            padding: const EdgeInsets.only(right: 8),
                            child: ChoiceChip(
                              label: Text(options[i].label),
                              selected: _styleIndex == i,
                              onSelected: options[i].enabled
                                  ? (_) => _onStyleSelected(i)
                                  : null,
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                  child: Wrap(
                    spacing: 8,
                    children: [
                      ActionChip(
                        avatar: const Icon(Icons.route, size: 16),
                        label: const Text('Trail catalog'),
                        onPressed: _openTrailCatalog,
                      ),
                    ],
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

extension on MapStyleOption {
  MapStyleOption withEnabled(bool enabled) => MapStyleOption(
        label: label,
        styleUrl: styleUrl,
        enabled: enabled,
      );
}

/// Offline pack badge reflecting the real [PackStore] state.
class OfflinePackBadge extends StatelessWidget {
  const OfflinePackBadge({super.key, required this.state});

  final PackBadgeState state;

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
          Icon(state.icon, size: 14, color: colors.primary),
          const SizedBox(width: 4),
          Text(state.label, style: theme.textTheme.labelSmall),
        ],
      ),
    );
  }
}
