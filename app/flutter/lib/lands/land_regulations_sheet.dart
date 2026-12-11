/// Public-land inspector sheet: shown when the user taps the map over a
/// `public-lands` feature.
///
/// Shows the agency name, the unit name, the typical rules, the ruleset
/// snapshot date, the disclaimer, and tappable deep links to the agency's
/// live alerts and source data (§3.4). If the pack or layer is missing, the
/// sheet says so plainly rather than showing an empty result.
library;

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import 'land_regulations.dart';
import 'public_lands_feature_query.dart';

/// Tap result handling for the map screen.
class PublicLandsInspector {
  PublicLandsInspector({
    required this.repository,
    required this.featureQuery,
  });

  final LandRegulationsRepository repository;
  final PublicLandsFeatureQuery featureQuery;

  /// Result of handling a map tap.
  Future<PublicLandsLookupOutcome> lookupAtPoint({
    required double lat,
    required double lon,
  }) async {
    if (!featureQuery.isLayerLoaded) {
      return const PublicLandsLookupOutcome.layerMissing(
          message:
              'Public-land boundaries are not on this map yet. Install the '
              '"Public Lands" regional pack and switch the map style to the '
              'public-lands overlay to inspect land agencies here.');
    }
    final features = await featureQuery.featuresAt(lat: lat, lon: lon);
    if (features.isEmpty) {
      return const PublicLandsLookupOutcome.notPublicLand();
    }
    final rendered = features.first.toPublicLandFeature();
    if (rendered == null) {
      return const PublicLandsLookupOutcome.notPublicLand();
    }
    final lookup = await repository.lookupFeature(rendered);
    return PublicLandsLookupOutcome.found(lookup: lookup);
  }
}

/// Outcome of a tap lookup.
class PublicLandsLookupOutcome {
  const PublicLandsLookupOutcome.found({required this.lookup})
      : kind = _kindFound,
        message = null,
        wasPublicLand = true;

  const PublicLandsLookupOutcome.notPublicLand()
      : kind = _kindNotPublicLand,
        lookup = null,
        message = null,
        wasPublicLand = false;

  const PublicLandsLookupOutcome.layerMissing({required this.message})
      : kind = _kindLayerMissing,
        lookup = null,
        wasPublicLand = false;

  static const _kindFound = 'found';
  static const _kindNotPublicLand = 'not_public_land';
  static const _kindLayerMissing = 'layer_missing';

  final String kind;
  final LandRegulationLookup? lookup;
  final String? message;
  final bool wasPublicLand;
}

/// The inspector bottom sheet.
///
/// [layerMissingMessage] is shown when the `public-lands` pack/layer is not
/// installed; [noLandMessage] when the tap landed on land with no
/// public-land polygon.
class LandRegulationsSheet extends StatelessWidget {
  const LandRegulationsSheet({
    super.key,
    required this.outcome,
    this.layerMissingMessage,
    this.noLandMessage =
        'This point is not on a public-land polygon. That usually means '
            'private or unmapped land — respect posted boundaries.',
  });

  final PublicLandsLookupOutcome outcome;
  final String? layerMissingMessage;
  final String noLandMessage;

  static Future<void> show(
    BuildContext context, {
    required PublicLandsLookupOutcome outcome,
    String? layerMissingMessage,
  }) {
    return showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => SingleChildScrollView(
        child: LandRegulationsSheet(
          outcome: outcome,
          layerMissingMessage: layerMissingMessage,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    switch (outcome.kind) {
      case 'layer_missing':
        return Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(children: [
                Icon(Icons.public_off, color: theme.colorScheme.primary),
                const SizedBox(width: 8),
                // Expanded: the title wraps on a narrow phone instead of
                // overflowing the row.
                Expanded(
                  child: Text('Public lands not installed',
                      style: theme.textTheme.titleMedium),
                ),
              ]),
              const SizedBox(height: 8),
              Text(outcome.message ?? layerMissingMessage ?? '',
                  style: theme.textTheme.bodyMedium),
            ],
          ),
        );
      case 'not_public_land':
        return Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Not mapped public land',
                  style: theme.textTheme.titleMedium),
              const SizedBox(height: 8),
              Text(noLandMessage, style: theme.textTheme.bodyMedium),
            ],
          ),
        );
      case 'found':
        return _FoundLandPanel(lookup: outcome.lookup!);
      default:
        return Padding(
          padding: const EdgeInsets.all(20),
          child: Text('Unexpected lookup state',
              style: theme.textTheme.bodyMedium),
        );
    }
  }
}

class _FoundLandPanel extends StatelessWidget {
  const _FoundLandPanel({required this.lookup});

  final LandRegulationLookup lookup;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final agency = lookup.agency;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (agency != null)
            Text(agency.name, style: theme.textTheme.titleLarge)
          else
            Text('Unknown agency: rules not bundled',
                style: theme.textTheme.titleLarge),
          if (lookup.unitName.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(lookup.unitName, style: theme.textTheme.bodyMedium),
          ],
          const SizedBox(height: 12),
          if (agency != null) ...[
            if (agency.notes.isNotEmpty) ...[
              Text(agency.notes, style: theme.textTheme.bodyMedium),
              const SizedBox(height: 12),
            ],
            Text('Typical rules', style: theme.textTheme.titleSmall),
            const SizedBox(height: 4),
            for (final entry in agency.typicalRules.fields.entries)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Text(
                  '${_prettyKey(entry.key)}: ${entry.value}',
                  style: theme.textTheme.bodyMedium,
                ),
              ),
            const SizedBox(height: 12),
          ],
          // Honesty rule: static rules are never authoritative.
          Row(
            children: [
              Icon(Icons.info_outline,
                  size: 14, color: theme.colorScheme.tertiary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  'Rules snapshot: ${lookup.snapshotDate} · may be outdated',
                  style: theme.textTheme.labelSmall,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(lookup.disclaimer, style: theme.textTheme.bodySmall),
          const SizedBox(height: 12),
          if (agency != null) ...[
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                if (agency.liveAlertsUrl.isNotEmpty)
                  OutlinedButton.icon(
                    icon: const Icon(Icons.campaign, size: 18),
                    label: const Text('Live alerts'),
                    onPressed: () => _launch(context, agency.liveAlertsUrl),
                  ),
                if (agency.dataUrl.isNotEmpty)
                  OutlinedButton.icon(
                    icon: const Icon(Icons.dataset_outlined, size: 18),
                    label: const Text('Source data'),
                    onPressed: () => _launch(context, agency.dataUrl),
                  ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
                'Verify closures and restrictions with the agency before you go.',
                style: theme.textTheme.labelSmall),
          ],
        ],
      ),
    );
  }

  String _prettyKey(String key) {
    final words = key.replaceAll('_', ' ').split(' ');
    return [
      for (final word in words)
        if (word.isNotEmpty) word[0].toUpperCase() + word.substring(1),
    ].join(' ');
  }

  Future<void> _launch(BuildContext context, String url) async {
    final uri = Uri.tryParse(url);
    // Only https links are opened: an http (or custom-scheme) link could be
    // intercepted or would hand data to an arbitrary handler.
    if (uri == null || uri.scheme != 'https') {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Only https links can be opened ($url)')),
        );
      }
      return;
    }
    if (!await canLaunchUrl(uri)) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not open $url')),
        );
      }
      return;
    }
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }
}
