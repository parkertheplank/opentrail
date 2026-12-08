import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:opentrail/main.dart';
import 'package:opentrail/map/map_screen.dart' show kMapStyles;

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

  testWidgets('style switcher has Phase 1 placeholders marked unavailable',
      (tester) async {
    // Sanity-check the style table itself (pure data, no platform channels).
    expect(kMapStyles.length, 4);
    expect(kMapStyles.first.label, 'Topo Vector');
    expect(kMapStyles.first.available, isTrue);
    for (final style in kMapStyles.skip(1)) {
      expect(style.available, isFalse, reason: '${style.label} is Phase 1');
    }
  });
}
