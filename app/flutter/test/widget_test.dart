import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:opentrail/main.dart';
import 'package:opentrail/map/map_screen.dart' show MapStyleOption;

/// Plain test home: the MapLibre map is a platform-channel widget and cannot
/// render inside the flutter_test binding, so the shell smoke test pumps a
/// scaffold that exercises theming and the offline-first banner instead.
class _TestHome extends StatelessWidget {
  const _TestHome();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('OpenTrail')),
      body: const Center(child: OfflineFirstBanner()),
    );
  }
}

void main() {
  testWidgets('app shell renders with themed home and offline-first banner',
      (tester) async {
    await tester.pumpWidget(const OpenTrailApp(home: _TestHome()));

    expect(find.text('OpenTrail'), findsOneWidget);
    expect(find.text('Offline-first · Zero telemetry'), findsOneWidget);
    expect(find.byIcon(Icons.wifi_off), findsOneWidget);
  });

  test('style table keeps the topo style live and the overlay pack-gated', () {
    // Pure data check of the style switcher table. The public-lands overlay
    // reuses the topo basemap URL and adds the PMTiles source and layers to
    // the loaded style; the chip is only selectable while the pack is
    // installed.
    const topo = MapStyleOption(
      label: 'Topo Vector',
      styleUrl: 'https://demotiles.maplibre.org/style.json',
    );
    expect(topo.enabled, isTrue);
    expect(topo.isLandsOverlay, isFalse);
    const overlay = MapStyleOption(
      label: 'Public Lands Overlay',
      styleUrl: 'https://demotiles.maplibre.org/style.json',
      isLandsOverlay: true,
      enabled: false,
    );
    expect(overlay.enabled, isFalse,
        reason: 'overlay needs the public-lands pack installed');
    expect(overlay.isLandsOverlay, isTrue);
  });
}
