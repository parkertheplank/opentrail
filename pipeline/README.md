# OpenTrail Data Pipeline

Builds the regional offline data packs that ship to the OpenTrail app:
vector basemaps (PMTiles), public-lands overlays, Terrarium DEM terrain,
trail catalogs (SQLite), trail-snapping graphs (`.otg`), and Ed25519-signed
pack manifests.

## Stages

| # | Stage | Tool | Output |
|---|-------|------|--------|
| 1 | OSM region extract download | `curl` (Geofabrik) | `*.osm.pbf` |
| 2 | Vector basemap | [Planetiler](https://github.com/onthegomap/planetiler) (Docker) | `base.pmtiles` |
| 3 | Public lands overlay | [Tippecanoe](https://github.com/felt/tippecanoe) 2.x (Docker) | `lands.pmtiles` |
| 4 | Terrain (DEM) | `opentrail-pipeline build-dem` (Rust, local) | `dem.pmtiles` |
| 5 | Trail catalog | `opentrail-pipeline build-catalog` (Rust, local) | `catalog.sqlite` |
| 6 | Trail-snapping graph | `opentrail-pipeline build-otg` (Rust, local) | `*-trails.otg` |
| 7 | Graph inspection | `opentrail-pipeline inspect-otg` | stdout report |
| 8 | Signed pack manifest | `keygen` / `sign-manifest` / `verify-manifest` | `manifest.json` + keys |

### Stage 2 — vector basemap (`base.pmtiles`)

```sh
# Full-region (defaults: minzoom 0, maxzoom 12)
./pipeline/scripts/build_base.sh --input region.osm.pbf --output out/base.pmtiles

# Bounded build (Planetiler bounds order: minLon,minLat,maxLon,maxLat)
./pipeline/scripts/build_base.sh \
  --input colorado-latest.osm.pbf --output out/base.pmtiles \
  --minzoom 0 --maxzoom 14 --bounds=-106.05,39.85,-104.98,40.65
```

Runs the [Planetiler Docker image](https://ghcr.io/onthegomap/planetiler)
(pinned to `ghcr.io/onthegomap/planetiler:0.11.2`, a tag verified to exist)
with the OpenTrail **hiking profile** in
[`pipeline/planetiler/opentrail-hiking.yml`](planetiler/opentrail-hiking.yml) —
a [planetiler-custommap](https://github.com/onthegomap/planetiler/tree/main/planetiler-custommap)
YAML schema that keeps only what a hiking map needs:

- `trails` — `highway=path|footway|steps|track|bridleway|cycleway|pedestrian` with
  `name/ref/surface/sac_scale/trail_visibility/tracktype` attributes;
- `roads` — drivable context roads (major roads from zoom 6, minor from 10–12);
- `water` / `waterway` — water polygons and river/stream lines;
- `peaks` — `natural=peak|volcano|saddle` points with `name/ele/prominence`;
- `park` — `leisure=park|nature_reserve|garden`, `boundary=national_park|protected_area`,
  `landuse=forest` polygons;
- `boundary` — `boundary=administrative` lines for `admin_level` 2 and 4;
- `place` — settlement labels (city…farm) with `population`.

The profile is OSM-only: it downloads nothing else. **Contour lines are not
part of the vector basemap** — terrain is rendered from the separate Terrarium
`dem.pmtiles` pack (hillshade / 3D terrain in MapLibre), which supersedes
vector contours. Standard CLI flags only: `--schema`, `--osm_path`, `--output`,
`--minzoom`, `--maxzoom`, and optional `--bounds` (minLon,minLat,maxLon,maxLat).

### Stage 3 — public lands (`lands.pmtiles`)

```sh
./pipeline/scripts/build_lands.sh \
  --input pad-us.geojson [--input blm-sma.geojson ...] \
  --output out/lands.pmtiles
```

Accepts GeoJSON or shapefile inputs (PAD-US; BLM Surface Management Agency when
supplied) and produces one vector layer named **`public-lands`** whose features
carry the agency/type, unit name, and source unit id used by the app's
tap-to-inspect panel. Properties kept are controlled by `LAND_PROPERTIES`
(default: `unit_name,unit_id,agency,type,manager,management_type,ownership_type,gap_status`).

The app (`app/flutter/lib/lands/land_regulations.dart`) reads agency ids from
`agency`/`agency_id`/`type`/`mgrs_type`/`own_type` and the unit name from
`unit_name`/`unit`/`name`/`park_name`/`forest_name`. Tippecanoe cannot rename
properties, so raw PAD-US GeoJSON must be renamed to those names first —
`build_lands.sh`'s header documents the PAD-US column mapping
(`Unit_Nm`→`unit_name`, `Mang_Typ`→`mgrs_type`, `Mang_Nm`→`agency` with values
normalized to ruleset agency ids, `Own_Typ`→`own_type`, `GAP_Sts`→`gap_status`)
and gives a ready-to-use `jq` rename filter.

Zoom 0–12 tippecanoe settings, and why:

| Flag | Meaning |
|------|---------|
| `--minimum-zoom=0 --maximum-zoom=12` | the zoom range the app uses |
| `--drop-fraction-as-needed` | drop a fraction of features per zoom so low-zoom tiles stay under the 500 KB limit (PAD-US is dense worldwide) |
| `--no-tile-stats` | skip `tilestats` metadata — smaller archive, nothing in the app reads it |
| `--include=...` | keep only the properties the tap-to-inspect panel needs |

There is **no official prebuilt Tippecanoe Docker image** (`ghcr.io/mapbox/tippecanoe`
does not exist, and the Docker Hub images are frozen on Tippecanoe 1.x, which
cannot write PMTiles). On first use the script builds the maintained
[felt/tippecanoe](https://github.com/felt/tippecanoe) **2.79.0** from source
inside Docker ([`pipeline/docker/tippecanoe.Dockerfile`](docker/tippecanoe.Dockerfile))
and Docker caches it; set `TIPPECANOE_IMAGE` to use your own Tippecanoe ≥ 2.x
image instead.

### Stage 4 — terrain (`dem.pmtiles`, Terrarium)

```sh
opentrail-pipeline build-dem \
  --input dem.tif --output out/dem.pmtiles --min-zoom 0 --max-zoom 12
```

Reads a single-band GeoTIFF elevation raster and streams Web-Mercator XYZ
tiles, each encoded as a 256×256 PNG in RGB **Terrarium** encoding:
`elevation = (R*256 + G + B/256) - 32768` (decoded on-device by
`opentrail_core::dem::decode_terrarium_rgb`). Nodata/missing cells are encoded
as `(0,0,0)`, which decodes to **-32768 m** — treat that value as void.

Constraints on the input raster:

- **Single CRS, EPSG:4326 or EPSG:3857** (checked via the GeoTIFF
  `GeoKeyDirectory`); anything else is rejected.
- North-up, axis-aligned (GDAL-style single `ModelTiepoint` +
  `ModelPixelScale`; a grid of multiple tiepoints is rejected). Both
  `PixelIsArea` and `PixelIsPoint` rasters are supported (`GTRasterTypeGeoKey`
  1 or 2) — point rasters are sampled at the nearest cell center.
- **No antimeridian crossing** — the raster must not span ±180°; this is
  rejected explicitly (including Web Mercator input east of 180°).
- USGS 3DEP (US) and Copernicus GLO-30 (global) GeoTIFFs both work.

Implementation: pure Rust — the [`tiff`](https://crates.io/crates/tiff) crate
reads the raster (GeoTIFF tags are first-class tags there; the alternative
`geotiff` crate is unmaintained since 2022 and hides the raw tags), the
[`png`](https://crates.io/crates/png) crate encodes tiles, and the
[`pmtiles`](https://crates.io/crates/pmtiles) crate writes the PMTiles v3
archive. Tiles are rendered and written **one at a time** (streaming), and the
GeoTIFF source is decoded **window by window** (strip or tile): only a bounded
FIFO cache of decoded windows is held in memory (at most 64 windows, 4 bytes
per cell) — the full raster is never materialized, so peak memory is a few
windows plus the current output tile rather than the whole raster.

### Stage 5 — trail catalog (`catalog.sqlite`)

```sh
opentrail-pipeline build-catalog \
  --input region.osm.pbf --output out/catalog.sqlite [--min-distance-m 500]
```

Extracts every OSM hiking route relation (`route=hiking|footway|walking`) and
treats its member ways as an **undirected graph** joined at shared nodes.
Ways missing from the extract are simply absent (the route is not rejected as
a whole), and a way with a node that has no coordinates is split at that
node. The graph is split at every node whose degree is not 2, so the result
is a set of non-branching polylines — a route with alternates or side trails
yields several rows that share one `osm_id`, ordered longest first
(`segment_no` 0 = longest, then 1, 2, ...; `is_loop` is per polyline).
Relation members that are themselves hiking route relations (super-routes)
are resolved recursively, up to a bounded nesting depth. Polylines shorter
than `--min-distance-m` are dropped (counted per polyline). The haversine
length uses the [`geo`](https://crates.io/crates/geo) crate; the database is
written with [`rusqlite`](https://crates.io/crates/rusqlite) (bundled SQLite,
R-Tree enabled) to a temp file and renamed atomically on success; everything
runs in one transaction, followed by `VACUUM`.

**Schema contract** (the Flutter app is written against this — do not change
without bumping `meta.schema_version`):

```sql
CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);
-- rows: ('schema_version', '2'), ('built_at', RFC 3339), ('source', input path)

CREATE TABLE routes (
  id INTEGER PRIMARY KEY,
  osm_id INTEGER NOT NULL,
  segment_no INTEGER NOT NULL,   -- 0 for the longest polyline of a route
  name TEXT, ref TEXT,
  distance_m REAL NOT NULL, is_loop INTEGER NOT NULL,
  min_lat REAL NOT NULL, max_lat REAL NOT NULL, min_lon REAL NOT NULL, max_lon REAL NOT NULL,
  tags_json TEXT NOT NULL,
  geometry BLOB NOT NULL
);
CREATE INDEX idx_routes_osm_id ON routes (osm_id);
CREATE VIRTUAL TABLE route_rtree USING rtree(id, min_lat, max_lat, min_lon, max_lon);
```

`geometry` is little-endian: a `u32` point count followed by that many
`f64 lat, f64 lon` pairs (8-byte little-endian each). Bounding-box queries go
through `route_rtree`; `tags_json` is a JSON object of all relation tags.

**Antimeridian**: a polyline that crosses ±180° is stored with its true
wrapped bounds in `routes`, where `min_lon > max_lon` signals the crossing.
Its `route_rtree` row spans the full longitude range
`(-180, 180)` at its latitude band so bounding-box queries from either side
still find it — SQLite R-tree rows have a unique `id` and cannot represent a
wrapped longitude span directly, and the app joins `routes.id =
route_rtree.id`.

### Stage 6 — trail-snapping graph (`.otg`)

`build-otg` keeps ways with `highway` in
`path|footway|track|bridleway|cycleway|steps|pedestrian|service` and excludes
`access=private|no`. The optional `--prune-islands <min_nodes>` flag drops
disconnected components with fewer than `min_nodes` nodes before writing the
graph (the largest component is always kept), which keeps regional packs
routable across the main trail network instead of littering snap targets on
tiny fragments. It is off by default. `sign-manifest` hashes `.pmtiles`/`.otg`/`.sqlite` files
(SHA-256) into the manifest; `verify-manifest` checks the Ed25519 signature.
Per-file checksum verification against a downloaded pack is a core-crate
library function (`opentrail_core::manifest::verify_sha256`) used by the app's
offline-readiness check.

## Dependencies

- **Docker** — Planetiler and Tippecanoe run in containers; nothing else
  needs a container.
- **Rust (stable)** — the `opentrail-pipeline` CLI builds locally
  (`cargo build -p opentrail-pipeline`); DEM/catalog/graph stages need no Docker.
- `curl` — for the Geofabrik extract.

## Quick start: small test region

```sh
./pipeline/scripts/build_test_region.sh
```

Defaults to the tiny District-of-Columbia extract. Override the region with
any Geofabrik path:

```sh
OSM_REGION=north-america/us/rhode-island-latest.osm.pbf ./pipeline/scripts/build_test_region.sh
```

All artifacts land in `pipeline/out/` (gitignored). `pipeline/out/keys/`
contains a **private Ed25519 signing key** — never commit or share it; only
`opentrail-signing-key.pub` belongs with published manifests.

## CLI

```
opentrail-pipeline build-otg     --input region.osm.pbf --output region.otg \
                                 [--prune-islands min_nodes]
opentrail-pipeline inspect-otg   --input region.otg [--from lat,lon --to lat,lon]
opentrail-pipeline build-catalog --input region.osm.pbf --output catalog.sqlite \
                                 [--min-distance-m 500]
opentrail-pipeline build-dem     --input dem.tif --output dem.pmtiles \
                                 [--min-zoom 0] [--max-zoom 12]
opentrail-pipeline keygen        --out-dir keys/
opentrail-pipeline sign-manifest --packs-dir out/ --region id --mirror url \
                                 --private-key keys/opentrail-signing-key \
                                 --output out/manifest.json
opentrail-pipeline verify-manifest --manifest out/manifest.json \
                                 --public-key keys/opentrail-signing-key.pub
```

## Test fixtures & CI

`pipeline/test-fixtures/` holds tiny committed fixtures used by CI and tests:

- `mini.osm.pbf` (~1 KB) — hiking routes (continuous, discontinuous, too short),
  trails, a water polygon, a park polygon, a boundary line, a peak and a
  village. Regenerate with
  `cargo run -p opentrail-pipeline --example make_mini_osm_pbf -- pipeline/test-fixtures/mini.osm.pbf`.
- `lands.geojson` (few hundred bytes) — two public-land polygons with the
  default `LAND_PROPERTIES` keys.

The Flutter app bundles `pipeline/rules/us-public-lands-v1.json` as the asset
`app/flutter/assets/us-public-lands-v1.json`. The two copies must stay byte
identical; `pipeline/scripts/check_rules_sync.sh` fails when they drift and
runs as a CI step in the `pipeline` job. After editing the ruleset, copy it
into `app/flutter/assets/` (the script's error message prints the command).

The `pipeline` CI job runs `build_base.sh` and `build_lands.sh` end-to-end in
GitHub Actions' Docker on these fixtures, proving the Docker stages work
without local Docker. The DEM and catalog stages are exercised by
`cargo test --workspace` (synthetic GeoTIFF / OSM PBF fixtures generated in
the tests).

## Regulation rulesets

`rules/` holds versioned, dated JSON rulesets (e.g.
`us-public-lands-v1.json`) that ship inside map packs. Static rules are never
presented as authoritative: every ruleset carries a `snapshot_date`, a
disclaimer, and official live-alert/fire-restriction URLs that the app deep-links to.

## Layout

```
pipeline/
├── cli/                 # opentrail-pipeline Rust CLI (workspace member)
│   ├── examples/        # fixture generators (make_mini_osm_pbf)
│   └── tests/           # CLI integration tests
├── planetiler/          # Planetiler custom hiking profile (YAML schema)
├── docker/              # Tippecanoe image built from source (no official image)
├── rules/               # versioned public-land regulation rulesets
├── scripts/             # build_base.sh, build_lands.sh, build_test_region.sh
├── test-fixtures/       # tiny committed fixtures for tests and CI
└── out/                 # build artifacts (gitignored; contains keys)
```
