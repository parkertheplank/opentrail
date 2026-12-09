/// "Verify Offline Readiness" check (§10 of the architecture plan).
///
/// Given a route bounding box and the installed packs, reports which of the
/// four pack capabilities — vector base, DEM terrain, public lands, trail
/// graph — are present for that area. The result is a list of
/// human-readable lines meant to be shown directly to the user; the app must
/// never claim offline readiness it cannot prove.
library;

import 'dart:io';

import 'pack_store.dart';

/// The bounding box of a route or map area.
class AreaBoundingBox {
  const AreaBoundingBox({
    required this.minLat,
    required this.maxLat,
    required this.minLon,
    required this.maxLon,
  });

  final double minLat;
  final double maxLat;
  final double minLon;
  final double maxLon;
}

/// Capability types a pack can provide.
enum PackCapability {
  vectorBase,
  demTerrain,
  publicLands,
  trailGraph,
}

extension PackCapabilityLabel on PackCapability {
  String get label {
    switch (this) {
      case PackCapability.vectorBase:
        return 'Vector base map';
      case PackCapability.demTerrain:
        return 'DEM terrain';
      case PackCapability.publicLands:
        return 'Public-land boundaries';
      case PackCapability.trailGraph:
        return 'Trail graph';
    }
  }
}

/// One line of the readiness result.
class ReadinessLine {
  const ReadinessLine({
    required this.capability,
    required this.present,
    required this.message,
  });

  final PackCapability capability;

  /// True when the capability is available for the queried area.
  final bool present;

  /// Human-readable result, e.g. `Vector base map — installed (dc-base,
  /// built 2026-12-08)`.
  final String message;
}

/// Report of [OfflineReadinessCheck.check]. Kept as a plain class so the UI
/// can attach timestamps or per-area caching later.
class OfflineReadinessResult {
  const OfflineReadinessResult({required this.region, required this.lines});

  /// Region resolved for the bounding box, or null when no pack region
  /// covers it.
  final String? region;
  final List<ReadinessLine> lines;

  bool get allPresent => lines.every((l) => l.present);
}

/// Reports which pack capabilities are ready for an area.
///
/// [regionForBoundingBox] resolves the bounding box to a region id (for
/// example `us-district-of-columbia`). In Phase 1 this is provided by the
/// caller until region lookup through the catalog arrives; the check is
/// honest about a region it cannot resolve.
class OfflineReadinessCheck {
  OfflineReadinessCheck({
    required this.packStore,
    required this.regionForBoundingBox,
  });

  final PackStore packStore;

  /// Resolves a bounding box to the region id whose packs cover it, or null
  /// when no installed region covers the area.
  final String? Function(AreaBoundingBox box) regionForBoundingBox;

  /// Checks the installed packs for [box].
  Future<OfflineReadinessResult> check(AreaBoundingBox box) async {
    final region = regionForBoundingBox(box);
    final packs = await packStore.installedPacks();
    final covering = region == null
        ? const <InstalledPack>[]
        : [
            for (final p in packs)
              if (p.region == region) p
          ];

    final lines = <ReadinessLine>[];
    for (final capability in PackCapability.values) {
      final match = _packForCapability(capability, covering);
      if (match == null) {
        lines.add(ReadinessLine(
          capability: capability,
          present: false,
          message: region == null
              ? '${capability.label} — not installed: no pack region covers '
                  'this area yet'
              : '${capability.label} — not installed for $region',
        ));
      } else {
        // The install record alone is not proof: the file itself must
        // still exist and match the SHA-256 recorded from the signed
        // manifest at install time (cached per size+mtime by the store).
        final ready = await packStore.isPackReady(match.id);
        lines.add(ReadinessLine(
          capability: capability,
          present: ready,
          message: ready
              ? '${capability.label} — installed (${match.id}, built ${match.builtAt})'
              : '${capability.label} — installed record found (${match.id}) '
                  'but the pack file is missing or does not match its '
                  'recorded checksum; re-download the pack',
        ));
      }
    }
    return OfflineReadinessResult(region: region, lines: lines);
  }

  InstalledPack? _packForCapability(
    PackCapability capability,
    List<InstalledPack> covering,
  ) {
    // Pack kinds by capability. `pmtiles` packs distinguish vector base,
    // DEM, and public lands by filename until the pipeline settles final
    // naming (`base.pmtiles`, `dem.pmtiles`, `lands.pmtiles` per §3.3).
    bool matches(InstalledPack p) {
      final filename = p.path.split(Platform.pathSeparator).last;
      switch (capability) {
        case PackCapability.trailGraph:
          return p.kind == 'otg';
        case PackCapability.vectorBase:
          return p.kind == 'pmtiles' && filename.startsWith('base');
        case PackCapability.demTerrain:
          return p.kind == 'pmtiles' && filename.startsWith('dem');
        case PackCapability.publicLands:
          return p.kind == 'pmtiles' && filename.startsWith('lands');
      }
    }

    for (final pack in covering) {
      if (matches(pack)) return pack;
    }
    return null;
  }
}
