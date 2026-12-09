/// Public-land regulations: the bundled versioned ruleset (§3.4) and the
/// offline tap-to-inspect lookup.
///
/// The rules JSON (`pipeline/rules/us-public-lands-v1.json`) is bundled as
/// an app asset. The `public-lands` map layer pack carries polygon features
/// whose properties include the agency/type and the unit name; tapping a
/// point looks the agency up in this ruleset and shows its typical rules,
/// the snapshot date, the disclaimer, and live-alert deep links.
///
/// Honesty rule: static rules are never presented as authoritative. Every
/// rules panel shows when the ruleset was built and links to the agency's
/// live alerts.
library;

import 'dart:convert';

import 'package:flutter/services.dart' show AssetBundle, rootBundle;

/// Failure to load or look up the ruleset.
class LandRegulationsException implements Exception {
  LandRegulationsException(this.message);

  final String message;

  @override
  String toString() => 'LandRegulationsException: $message';
}

/// Typical rules block of an agency entry (open text fields from the
/// pipeline ruleset).
class AgencyTypicalRules {
  const AgencyTypicalRules(this.fields);

  /// `typical_rules` object as key → text; the pipeline keeps it
  /// schema-light on purpose (per-agency key sets vary).
  final Map<String, String> fields;
}

/// One agency in the ruleset.
class LandAgency {
  const LandAgency({
    required this.id,
    required this.name,
    required this.dataSource,
    required this.dataUrl,
    required this.liveAlertsUrl,
    required this.notes,
    required this.typicalRules,
  });

  final String id;
  final String name;

  /// Where the boundary polygons came from.
  final String dataSource;

  /// Link to the source data.
  final String dataUrl;

  /// Link to the agency's live alerts / closures page.
  final String liveAlertsUrl;
  final String notes;
  final AgencyTypicalRules typicalRules;

  static LandAgency fromJson(Map<String, Object?> json) => LandAgency(
        id: json['id'] as String,
        name: json['name'] as String,
        dataSource: (json['data_source'] as String?) ?? '',
        dataUrl: (json['data_url'] as String?) ?? '',
        liveAlertsUrl: (json['live_alerts_url'] as String?) ?? '',
        notes: (json['notes'] as String?) ?? '',
        typicalRules: AgencyTypicalRules({
          for (final e
              in ((json['typical_rules'] as Map<String, Object?>?) ?? const {})
                  .entries)
            e.key: e.value?.toString() ?? '',
        }),
      );
}

/// The loaded versioned ruleset.
class LandRegulationsRuleset {
  const LandRegulationsRuleset({
    required this.rulesetId,
    required this.version,
    required this.snapshotDate,
    required this.region,
    required this.disclaimer,
    required this.agencies,
  });

  final String rulesetId;
  final int version;
  final String snapshotDate;
  final String region;
  final String disclaimer;
  final List<LandAgency> agencies;

  static LandRegulationsRuleset fromJson(Map<String, Object?> json) {
    return LandRegulationsRuleset(
      rulesetId: json['ruleset_id'] as String,
      version: (json['version'] as num).toInt(),
      snapshotDate: json['snapshot_date'] as String,
      region: json['region'] as String,
      disclaimer: json['disclaimer'] as String,
      agencies: [
        for (final a in (json['agencies'] as List<Object?>?) ?? const [])
          LandAgency.fromJson(a! as Map<String, Object?>),
      ],
    );
  }
}

/// A public-land feature found under a map tap.
///
/// The map layer (`public-lands`) carries the agency/type and unit name as
/// feature properties; property key names may vary per source, so lookup is
/// tolerant of common variants.
class PublicLandFeature {
  const PublicLandFeature({required this.agencyId, required this.unitName});

  /// Agency id matching the ruleset (`blm`, `usfs`, `nps`, ...). Feature
  /// producers use the same ids; lookup normalizes case and whitespace.
  final String agencyId;
  final String unitName;

  /// Extracts a [PublicLandFeature] from map-layer feature properties.
  ///
  /// Recognized keys for agency: `agency`, `agency_id`, `type`, `mgrs_type`,
  /// `own_type`. Recognized keys for unit name: `unit_name`, `unit`,
  /// `name`, `park_name`, `forest_name`.
  static PublicLandFeature? fromProperties(Map<String, Object?> properties) {
    String? agency;
    String? unit;
    for (final key in const [
      'agency',
      'agency_id',
      'type',
      'mgrs_type',
      'own_type',
    ]) {
      final value = properties[key];
      if (value is String && value.trim().isNotEmpty) {
        agency = value.trim().toLowerCase();
        break;
      }
    }
    for (final key in const [
      'unit_name',
      'unit',
      'name',
      'park_name',
      'forest_name',
    ]) {
      final value = properties[key];
      if (value is String && value.trim().isNotEmpty) {
        unit = value.trim();
        break;
      }
    }
    if (agency == null) return null;
    return PublicLandFeature(agencyId: agency, unitName: unit ?? '');
  }
}

/// Loads and queries the bundled ruleset.
class LandRegulationsRepository {
  LandRegulationsRepository({AssetBundle? bundle})
      : _bundle = bundle ?? rootBundle;

  final AssetBundle _bundle;

  LandRegulationsRuleset? _ruleset;

  /// Loads the ruleset from the bundled asset (cached after first load).
  Future<LandRegulationsRuleset> loadRuleset() async {
    final cached = _ruleset;
    if (cached != null) return cached;
    final text = await _bundle.loadString('assets/us-public-lands-v1.json');
    final ruleset = LandRegulationsRuleset.fromJson(
        jsonDecode(text) as Map<String, Object?>);
    _ruleset = ruleset;
    return ruleset;
  }

  /// Looks up an agency by ruleset id.
  ///
  /// Comparison is case-insensitive; ids like `usfs-wilderness` match
  /// exactly as written.
  Future<LandAgency?> agencyById(String agencyId) async {
    final ruleset = await loadRuleset();
    final needle = agencyId.trim().toLowerCase();
    for (final agency in ruleset.agencies) {
      if (agency.id.toLowerCase() == needle) return agency;
    }
    return null;
  }

  /// Full result of a tap lookup, ready for the sheet.
  Future<LandRegulationLookup?> lookupFeature(PublicLandFeature feature) async {
    final ruleset = await loadRuleset();
    final agency = await agencyById(feature.agencyId);
    return LandRegulationLookup(
      agency: agency,
      unitName: feature.unitName,
      snapshotDate: ruleset.snapshotDate,
      disclaimer: ruleset.disclaimer,
    );
  }
}

/// Result of looking up a tapped feature against the ruleset.
class LandRegulationLookup {
  const LandRegulationLookup({
    required this.agency,
    required this.unitName,
    required this.snapshotDate,
    required this.disclaimer,
  });

  /// The matching agency, or null when the ruleset has no entry for the
  /// feature's agency id.
  final LandAgency? agency;

  /// Unit name carried by the map feature (may be empty).
  final String unitName;
  final String snapshotDate;
  final String disclaimer;
}
