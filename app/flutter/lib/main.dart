import 'package:flutter/material.dart';

import 'map/map_screen.dart';

void main() {
  runApp(const OpenTrailApp());
}

/// OpenTrail app shell: Material 3, dark/light system theme, zero telemetry.
///
/// The [home] parameter exists for widget tests and future flavor injection;
/// production builds use [MapScreen] with the catalog factory that opens the
/// installed catalog pack (`<documents>/packs/catalog.sqlite`) when present
/// and reports "catalog not installed" otherwise.
class OpenTrailApp extends StatelessWidget {
  const OpenTrailApp({super.key, this.home});

  final Widget? home;

  @override
  Widget build(BuildContext context) {
    final ColorScheme light =
        ColorScheme.fromSeed(seedColor: const Color(0xFF2E6B34));
    final ColorScheme dark = ColorScheme.fromSeed(
      seedColor: const Color(0xFF7BC47F),
      brightness: Brightness.dark,
    );
    return MaterialApp(
      title: 'OpenTrail',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(useMaterial3: true, colorScheme: light),
      darkTheme: ThemeData(useMaterial3: true, colorScheme: dark),
      themeMode: ThemeMode.system,
      home: home ?? const MapScreen(),
    );
  }
}

/// Persistent offline-first / privacy banner shown on the map shell.
///
/// OpenTrail is offline-first: maps, routes, terrain, and regulations work in
/// airplane mode. No analytics, no telemetry, no accounts — ever.
class OfflineFirstBanner extends StatelessWidget {
  const OfflineFirstBanner({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.wifi_off, size: 16, color: theme.colorScheme.primary),
        const SizedBox(width: 6),
        // Flexible instead of plain Text: inside a tight slot (a narrow
        // phone next to the pack badge) the label shrinks with an ellipsis
        // instead of overflowing.
        Flexible(
          child: Text(
            'Offline-first · Zero telemetry',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelMedium
                ?.copyWith(fontWeight: FontWeight.w600),
          ),
        ),
      ],
    );
  }
}
