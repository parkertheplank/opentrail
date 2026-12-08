# OpenTrail Data Pipeline

Builds the regional offline data packs that ship to the OpenTrail app:
vector basemaps (PMTiles), trail-snapping graphs (`.otg`), and
Ed25519-signed pack manifests.

## Stages

| # | Stage | Tool | Output |
|---|-------|------|--------|
| 1 | OSM region extract download | `curl` (Geofabrik) | `*.osm.pbf` |
| 2 | Vector basemap | [Planetiler](https://github.com/onthegomap/planetiler) (Docker) | `base.pmtiles` |
| 3 | Trail-snapping graph | `opentrail-pipeline build-otg` (Rust, local) | `*-trails.otg` |
| 4 | Graph inspection | `opentrail-pipeline inspect-otg` | stdout report |
| 5 | Signed pack manifest | `keygen` / `sign-manifest` / `verify-manifest` | `manifest.json` + keys |

Stage 2 uses the Planetiler **default profile** in Phase 0; the OpenTrail
hiking profile (trail catalog SQLite, hiking-only layers) lands in Phase 1.
Public-lands (`lands.pmtiles` from PAD-US/BLM/USFS via Tippecanoe) and DEM
(`dem.pmtiles`, Terrarium-encoded from 3DEP/Copernicus) stages are also
Phase 1 work.

## Dependencies

- **Docker** — Planetiler runs in a pinned official image; nothing else
  needs a container.
- **Rust (stable)** — the `opentrail-pipeline` CLI builds locally.
- `curl` — for the Geofabrik extract.

## Quick start: small test region

```sh
./pipeline/scripts/build_test_region.sh
```

Defaults to the tiny District-of-Columbia extract. Override the region with
any Geofabrik path:

```sh
OSM_REGION=us/rhode-island-latest.osm.pbf ./pipeline/scripts/build_test_region.sh
```

All artifacts land in `pipeline/out/` (gitignored). `pipeline/out/keys/`
contains a **private Ed25519 signing key** — never commit or share it; only
`opentrail-signing-key.pub` belongs with published manifests.

## CLI

```
opentrail-pipeline build-otg    --input region.osm.pbf --output region.otg
opentrail-pipeline inspect-otg  --input region.otg [--from lat,lon --to lat,lon]
opentrail-pipeline keygen       --out-dir keys/
opentrail-pipeline sign-manifest --packs-dir out/ --region id --mirror url \
                                 --private-key keys/opentrail-signing-key \
                                 --output out/manifest.json
opentrail-pipeline verify-manifest --manifest out/manifest.json \
                                 --public-key keys/opentrail-signing-key.pub
```

`build-otg` keeps ways with `highway` in
`path|footway|track|bridleway|cycleway|steps|pedestrian|service` and excludes
`access=private|no`. `sign-manifest` hashes `.pmtiles`/`.otg`/`.sqlite` files
(SHA-256) into the manifest; `verify-manifest` checks the Ed25519 signature.
Per-file checksum verification against a downloaded pack is a core-crate
library function (`opentrail_core::manifest::verify_sha256`) used by the app's
offline-readiness check.

## Regulation rulesets

`rules/` holds versioned, dated JSON rulesets (e.g.
`us-public-lands-v1.json`) that ship inside map packs. Static rules are never
presented as authoritative: every ruleset carries a `snapshot_date`, a
disclaimer, and official live-alert/fire-restriction URLs that the app deep-links to.

## Layout

```
pipeline/
├── cli/                 # opentrail-pipeline Rust CLI (workspace member)
├── rules/               # versioned public-land regulation rulesets
├── scripts/             # end-to-end region builds
└── out/                 # build artifacts (gitignored; contains keys)
```
