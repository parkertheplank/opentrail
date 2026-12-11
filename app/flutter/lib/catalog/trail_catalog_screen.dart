/// Trail catalog browser: lists routes in the current map area, shows a
/// detail view, and saves routes for offline use.
///
/// The catalog is read-only from the pack; "save for offline" stores a
/// route reference through [SavedRoutesRepository] (the encrypted vault
/// comes from the Rust core later — see the repository's documented
/// limitation about recorded GPS tracks).
library;

import 'package:flutter/material.dart';

import 'catalog_route.dart';
import 'saved_routes_repository.dart';
import 'trail_catalog_repository.dart';

/// Stateless catalog actions, injectable for tests.
class TrailCatalogController {
  TrailCatalogController({
    required this.repository,
    required this.savedRoutes,
  });

  final TrailCatalogRepository repository;
  final SavedRoutesRepository savedRoutes;

  List<CatalogRoute> routesInArea({
    required double minLat,
    required double maxLat,
    required double minLon,
    required double maxLon,
  }) {
    return repository.routesInBoundingBox(CatalogBoundingBox(
      minLat: minLat,
      maxLat: maxLat,
      minLon: minLon,
      maxLon: maxLon,
    ));
  }

  CatalogRoute? routeByOsmId(int osmId) => repository.routeByOsmId(osmId);

  Future<bool> isSaved(int osmId) => savedRoutes.isSaved(osmId);

  Future<bool> saveRoute(CatalogRoute route) =>
      savedRoutes.save(osmId: route.osmId, name: route.displayName);

  Future<bool> forgetRoute(CatalogRoute route) =>
      savedRoutes.forget(route.osmId);
}

/// Bottom sheet listing the routes in the visible map area.
///
/// [onRouteSelected] is invoked when the user taps a route so the map can
/// draw the route's line.
class TrailCatalogSheet extends StatefulWidget {
  const TrailCatalogSheet({
    super.key,
    required this.controller,
    required this.area,
    this.onRouteSelected,
  });

  final TrailCatalogController controller;

  /// Visible map area to query, as `minLat, maxLat, minLon, maxLon`.
  final CatalogBoundingBox area;

  final void Function(CatalogRoute route)? onRouteSelected;

  @override
  State<TrailCatalogSheet> createState() => _TrailCatalogSheetState();
}

class _TrailCatalogSheetState extends State<TrailCatalogSheet> {
  List<CatalogRoute>? _routes;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  void _load() {
    try {
      setState(() {
        _routes = widget.controller.routesInArea(
          minLat: widget.area.minLat,
          maxLat: widget.area.maxLat,
          minLon: widget.area.minLon,
          maxLon: widget.area.maxLon,
        );
        _error = null;
      });
    } on Exception catch (e) {
      setState(() => _error = e.toString());
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final routes = _routes;
    if (_error != null) {
      return Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Trail catalog', style: theme.textTheme.titleMedium),
            const SizedBox(height: 8),
            Text(
              'The catalog could not be read: $_error',
              style: theme.textTheme.bodyMedium,
            ),
          ],
        ),
      );
    }
    if (routes == null) {
      return const Padding(
        padding: EdgeInsets.all(24),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (routes.isEmpty) {
      return Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Trail catalog', style: theme.textTheme.titleMedium),
            const SizedBox(height: 8),
            Text(
              'No trails in the catalog for this map area. Browse a covered '
              'region, or install the regional pack.',
              style: theme.textTheme.bodyMedium,
            ),
          ],
        ),
      );
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 14, 20, 4),
          // No Row wrapper: the title wraps on narrow phones instead of
          // overflowing the sheet width.
          child: Text('Trails in this area (${routes.length})',
              style: theme.textTheme.titleMedium),
        ),
        Flexible(
          child: ListView.builder(
            shrinkWrap: true,
            itemCount: routes.length,
            itemBuilder: (context, index) {
              final route = routes[index];
              return _RouteListTile(
                route: route,
                controller: widget.controller,
                onSelected: () => widget.onRouteSelected?.call(route),
              );
            },
          ),
        ),
      ],
    );
  }
}

class _RouteListTile extends StatefulWidget {
  const _RouteListTile({
    required this.route,
    required this.controller,
    required this.onSelected,
  });

  final CatalogRoute route;
  final TrailCatalogController controller;
  final VoidCallback onSelected;

  @override
  State<_RouteListTile> createState() => _RouteListTileState();
}

class _RouteListTileState extends State<_RouteListTile> {
  bool _saved = false;

  @override
  void initState() {
    super.initState();
    widget.controller.isSaved(widget.route.osmId).then((saved) {
      if (mounted) setState(() => _saved = saved);
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final route = widget.route;
    return ListTile(
      title: Text(route.displayName),
      subtitle: Text(
        '${formatDistance(route.distanceM)}'
        '${route.ref.isNotEmpty ? ' · ${route.ref}' : ''}',
      ),
      trailing: Wrap(
        spacing: 4,
        children: [
          if (route.isLoop)
            Tooltip(
              message: 'Loop route — starts and ends at the same point',
              child:
                  Icon(Icons.sync, size: 16, color: theme.colorScheme.primary),
            ),
          if (_saved) const Icon(Icons.downloading, size: 16),
        ],
      ),
      onTap: widget.onSelected,
    );
  }
}

/// Route detail view with distance, tags, and the save-for-offline action.
class TrailRouteDetailSheet extends StatefulWidget {
  const TrailRouteDetailSheet({
    super.key,
    required this.route,
    required this.controller,
  });

  final CatalogRoute route;
  final TrailCatalogController controller;

  @override
  State<TrailRouteDetailSheet> createState() => _TrailRouteDetailSheetState();
}

class _TrailRouteDetailSheetState extends State<TrailRouteDetailSheet> {
  bool _saved = false;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    widget.controller.isSaved(widget.route.id).then((saved) {
      if (mounted) setState(() => _saved = saved);
    });
  }

  Future<void> _toggleSave() async {
    setState(() => _busy = true);
    try {
      if (_saved) {
        await widget.controller.forgetRoute(widget.route);
      } else {
        await widget.controller.saveRoute(widget.route);
      }
      if (mounted) {
        setState(() {
          _saved = !_saved;
          _busy = false;
        });
      }
    } on Exception catch (e) {
      if (mounted) {
        setState(() => _busy = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Save failed: $e')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final route = widget.route;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child:
                    Text(route.displayName, style: theme.textTheme.titleLarge),
              ),
              if (route.isLoop)
                Chip(
                    label: const Text('Loop'),
                    visualDensity: VisualDensity.compact),
            ],
          ),
          if (route.ref.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text('Route ${route.ref}', style: theme.textTheme.bodySmall),
          ],
          const SizedBox(height: 8),
          Text('Distance: ${formatDistance(route.distanceM)}'),
          Text('OSM id: ${route.osmId == 0 ? '—' : route.osmId}'),
          if (route.tags.isNotEmpty) ...[
            const SizedBox(height: 12),
            Text('Tags', style: theme.textTheme.titleSmall),
            const SizedBox(height: 4),
            for (final entry in route.tags.entries)
              Text('${entry.key}: ${entry.value}',
                  style: theme.textTheme.bodySmall),
          ],
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: _busy ? null : _toggleSave,
            icon: Icon(_saved ? Icons.delete_outline : Icons.offline_pin),
            label: Text(
                _saved ? 'Remove from saved for offline' : 'Save for offline'),
          ),
          const SizedBox(height: 8),
          Text(
            'Saved route references are stored temporary and unencrypted in '
            'the app documents directory for now; the encrypted vault '
            'replaces this when the Rust core ships. Recorded GPS tracks '
            'are never stored here.',
            style: theme.textTheme.labelSmall
                ?.copyWith(fontStyle: FontStyle.italic),
          ),
        ],
      ),
    );
  }
}
