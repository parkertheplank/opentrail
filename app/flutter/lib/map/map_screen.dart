import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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
import '../packs/packs_sheet.dart';
import '../main.dart' show OfflineFirstBanner;

/// The style URL for the topo vector basemap (demo tiles until our own
/// vector base pack style rendering lands).
const String kTopoStyleUrl = 'https://demotiles.maplibre.org/style.json';

/// Source id for the installed public-lands PMTiles pack.
const String kPublicLandsSourceId = 'public-lands-source';

/// Source layer name inside the lands PMTiles archive (pipeline contract:
/// tippecanoe --layer=public-lands).
const String kPublicLandsSourceLayer = 'public-lands';

/// Outline layer id drawn on top of the [kPublicLandsLayerId] fill.
const String kPublicLandsOutlineLayerId = 'public-lands-outline';

/// Basemap style options for the style switcher.
///
/// Topo Vector uses the MapLibre demo style until our own PMTiles style
/// rendering lands. The public-lands overlay keeps the same basemap but
/// adds a local PMTiles source for the installed `lands*.pmtiles` pack plus
/// a `public-lands` fill layer and an outline layer, so tap-to-inspect can
/// find rendered features. The chip is enabled only while the pack is
/// installed, and the overlay itself is only usable once the layers are
/// actually in the loaded style ([_MapScreenState._landsLayerReady]).
class MapStyleOption {
  const MapStyleOption({
    required this.label,
    required this.styleUrl,
    this.enabled = true,
    this.isLandsOverlay = false,
  });

  final String label;
  final String styleUrl;

  /// Whether the option is selectable right now (pack installed).
  final bool enabled;

  /// True when selecting this option means adding the public-lands overlay
  /// layers to the loaded style.
  final bool isLandsOverlay;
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

/// Builds the embedded map widget for the given style URL.
///
/// Injectable so widget tests can substitute a stub (the platform view
/// cannot render inside the flutter_test binding) and observe the style
/// string across rebuilds; production uses the default MapLibre widget.
typedef MapWidgetBuilder = Widget Function(String styleUrl);

/// Key of the embedded map slot. Constant across every build so the map's
/// element (and with it the native map view and its in-flight tile
/// requests) survives screen rebuilds; tests use it to assert the map is
/// never remounted.
const Key kMapWidgetKey = ValueKey('opentrail-map');

/// How long the map may take to report a loaded style before the screen
/// shows "map could not be loaded" instead of an unexplained blank map.
const Duration kStyleLoadWatchdogTimeout = Duration(seconds: 10);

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
    this.mapBuilder,
  });

  /// Resolves the app pack context (pack store, saved routes). Null in
  /// production means "load from platform directories lazily"; tests inject
  /// a completed future over a temp directory.
  final Future<AppPackContext>? packContextFuture;

  /// Opens the offline trail catalog.
  final TrailCatalogRepositoryFactory? catalogRepositoryFactory;

  /// Builds the embedded map widget; defaults to the real MapLibre widget.
  /// Tests inject a stub because platform views cannot render in the test
  /// binding, and use it to observe the style string across rebuilds.
  final MapWidgetBuilder? mapBuilder;

  @override
  State<MapScreen> createState() => _MapScreenState();
}

class _MapScreenState extends State<MapScreen> {
  int _styleIndex = 0;
  AppPackContext? _packContext;
  PackBadgeState _badgeState = PackBadgeState.loading;
  bool _landsPackInstalled = false;

  /// Absolute path of the installed `lands*.pmtiles` file, when present.
  String? _landsPmtilesPath;

  /// True only after the `public-lands` source and its fill and outline
  /// layers were added to the actually loaded style. The overlay chip and
  /// the tap-to-inspect query are both gated on this, so a failed style
  /// load is reported honestly instead of silently dropping taps.
  bool _landsLayerReady = false;
  MapLibreMapController? _mapController;
  List<Line> _activeRouteLines = const [];
  bool _catalogOpen = false;

  /// True when no style-loaded callback arrived within
  /// [kStyleLoadWatchdogTimeout] of the map being created or its style
  /// changing — the plugin (maplibre_gl 0.22) has no style-error callback,
  /// so this is the only honest way to report a failed style load instead
  /// of leaving an unexplained blank map area.
  bool _styleLoadFailed = false;
  Timer? _styleLoadWatchdog;
  final LandRegulationsRepository _landRegulationsRepository =
      LandRegulationsRepository();

  static const CameraPosition _kInitialCamera = CameraPosition(
    target: LatLng(40.015, -105.2705),
    zoom: 11,
  );

  /// Style options with the current pack gating applied.
  List<MapStyleOption> get _styleOptions => [
        const MapStyleOption(label: 'Topo Vector', styleUrl: kTopoStyleUrl),
        MapStyleOption(
          label: 'Public Lands Overlay',
          // The overlay keeps the topo basemap and adds the PMTiles source
          // plus its layers once the style has loaded.
          styleUrl: kTopoStyleUrl,
          isLandsOverlay: true,
          enabled: _landsPackInstalled,
        ),
      ];

  @override
  void initState() {
    super.initState();
    _loadPackContext();
    _startStyleLoadWatchdog();
  }

  @override
  void dispose() {
    _styleLoadWatchdog?.cancel();
    super.dispose();
  }

  /// Arms the style-load watchdog for the current (or upcoming) style.
  void _startStyleLoadWatchdog() {
    _styleLoadWatchdog?.cancel();
    _styleLoadWatchdog = Timer(
      kStyleLoadWatchdogTimeout,
      _onStyleLoadWatchdogFired,
    );
  }

  void _onStyleLoadWatchdogFired() {
    _styleLoadWatchdog = null;
    if (mounted && !_styleLoadFailed) {
      setState(() => _styleLoadFailed = true);
    }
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
    String? landsPath;
    for (final pack in packs) {
      final filename = pack.path.split(Platform.pathSeparator).last;
      if (pack.kind == 'pmtiles' && filename.startsWith('lands')) {
        landsPath = pack.path;
        break;
      }
    }
    if (!mounted) return;
    setState(() {
      _badgeState = state;
      _landsPackInstalled = landsPath != null;
      _landsPmtilesPath = landsPath;
    });
  }

  void _onStyleSelected(int index) {
    final option = _styleOptions[index];
    if (!option.enabled) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Public-lands overlay pack is not installed, so this style is '
            'not available yet.',
          ),
          duration: Duration(seconds: 2),
        ),
      );
      return;
    }
    setState(() => _styleIndex = index);
    // The style is being switched; if the new style never loads, the
    // watchdog reports it instead of leaving a blank map.
    _startStyleLoadWatchdog();
  }

  /// Status line shown over the map.
  ///
  /// Either a failed style load ("check your connection") or, while the
  /// MapLibre demo basemap is in use, an honest note that it only carries
  /// country-level data: the demo tileset stops at zoom 6, so at trail
  /// zooms it renders as one flat land color and the user must not mistake
  /// that for a broken map or a working offline basemap.
  String? get _mapStatusMessage {
    if (_styleLoadFailed) {
      return 'Map could not be loaded. Check your connection and retry.';
    }
    if (_styleOptions[_styleIndex].styleUrl == kTopoStyleUrl) {
      return 'Demo basemap: country-level detail only. Offline map packs '
          'will add trail detail.';
    }
    return null;
  }

  /// Adds the public-lands PMTiles source and its fill and outline layers
  /// to the actually loaded style. Called from [MapLibreMap]'s
  /// on-style-loaded callback whenever the style (re)loads; a failure to
  /// add them leaves [_landsLayerReady] false, which the tap handler
  /// reports honestly instead of dropping the outcome.
  Future<void> _installLandsOverlay(MapLibreMapController controller) async {
    final option = _styleOptions[_styleIndex];
    final path = _landsPmtilesPath;
    if (!option.isLandsOverlay || path == null) return;
    try {
      await controller.addSource(
        kPublicLandsSourceId,
        VectorSourceProperties(url: 'pmtiles://file://$path'),
      );
      await controller.addLayer(
        kPublicLandsSourceId,
        kPublicLandsLayerId,
        const FillLayerProperties(fillColor: '#4d7c4f', fillOpacity: 0.35),
        sourceLayer: kPublicLandsSourceLayer,
      );
      await controller.addLayer(
        kPublicLandsSourceId,
        kPublicLandsOutlineLayerId,
        const LineLayerProperties(lineColor: '#2E6B34', lineWidth: 1.5),
        sourceLayer: kPublicLandsSourceLayer,
      );
      if (!mounted) return;
      setState(() => _landsLayerReady = true);
    } on PlatformException {
      if (!mounted) return;
      setState(() => _landsLayerReady = false);
    }
  }

  void _onMapCreated(MapLibreMapController controller) {
    _mapController = controller;
  }

  /// The production map widget. The style string comes only from the
  /// [MapStyleOption] table (a fixed constant per option), so rebuilds of
  /// the screen never re-set the style, which would cancel in-flight
  /// requests and restart tile loading.
  Widget _buildEmbeddedMap(String styleUrl) {
    return MapLibreMap(
      styleString: styleUrl,
      initialCameraPosition: _kInitialCamera,
      myLocationEnabled: false,
      onMapCreated: _onMapCreated,
      onStyleLoadedCallback: _onStyleLoaded,
      onMapClick: (point, latLng) => _onMapTap(latLng),
    );
  }

  void _onStyleLoaded() {
    _styleLoadWatchdog?.cancel();
    _styleLoadWatchdog = null;
    if (mounted && _styleLoadFailed) {
      setState(() => _styleLoadFailed = false);
    }
    final controller = _mapController;
    if (controller != null) _installLandsOverlay(controller);
  }

  /// Map tap: inspect public land under the point (§3.4).
  ///
  /// When the `public-lands` layer is not in the loaded style, the sheet
  /// says so plainly ("pack not installed") instead of silently dropping
  /// the outcome; when no land feature is under the tap, nothing noisy
  /// happens.
  Future<void> _onMapTap(LatLng point) async {
    final packContext = _packContext;
    if (packContext == null) return;
    final query = _mapController == null
        ? null
        : MapLibrePublicLandsFeatureQuery(
            controller: _mapController!,
            isLayerLoaded: () => _landsLayerReady,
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
    if (!mounted) return;
    if (outcome.wasPublicLand || outcome.kind == 'layer_missing') {
      await LandRegulationsSheet.show(context, outcome: outcome);
    }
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
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Trail catalog is not installed. Install a regional '
              'pack that includes the catalog to browse trails here.',
            ),
            duration: Duration(seconds: 3),
          ),
        );
      }
    } finally {
      _catalogOpen = false;
    }
  }

  /// Opens the packs sheet so the user can fetch a signed manifest and
  /// download packs. Refreshes map state afterward so a newly installed
  /// lands pack makes the overlay available without restarting the app.
  Future<void> _openPacks() async {
    final packContext = _packContext;
    if (packContext == null) return;
    final changed = await showPacksSheet(context, packContext: packContext);
    if (changed && mounted) {
      await _refreshPackState();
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
      lines.add(
        await controller.addLine(
          LineOptions(
            geometry: geometry,
            lineColor: const Color(0xFF2E6B34).toHexStringRGB(),
            lineWidth: 4.0,
            lineOpacity: 0.9,
          ),
        ),
      );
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
    final buildMap = widget.mapBuilder ?? _buildEmbeddedMap;
    final statusMessage = _mapStatusMessage;
    return Scaffold(
      body: Stack(
        children: [
          // The key keeps the map's element — and with it the native map
          // view and its in-flight requests — alive across rebuilds; the
          // style string is a fixed constant per option, so no rebuild ever
          // re-sets the style.
          KeyedSubtree(
            key: kMapWidgetKey,
            child: buildMap(options[_styleIndex].styleUrl),
          ),
          SafeArea(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                  // Wrap, not Row+Spacer: on a narrow phone the pack badge
                  // drops to its own line instead of overflowing, and on a
                  // wide screen the two still sit on one row at the edges.
                  child: Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 8,
                    children: [
                      const OfflineFirstBanner(),
                      Semantics(
                        button: true,
                        label: 'Open packs',
                        child: InkWell(
                          borderRadius: BorderRadius.circular(20),
                          onTap: _openPacks,
                          child: OfflinePackBadge(state: _badgeState),
                        ),
                      ),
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
                if (statusMessage != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
                    child: Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 5,
                      ),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.surface.withValues(alpha: 0.9),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        statusMessage,
                        style: theme.textTheme.labelSmall,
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
                      ActionChip(
                        avatar: const Icon(Icons.download, size: 16),
                        label: const Text('Packs'),
                        onPressed: _openPacks,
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
                    style: theme.textTheme.labelSmall?.copyWith(
                      fontStyle: FontStyle.italic,
                    ),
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
          // Flexible: the badge never forces its full label width on a
          // narrow phone row.
          Flexible(
            child: Text(
              state.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelSmall,
            ),
          ),
        ],
      ),
    );
  }
}
