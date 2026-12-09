#!/usr/bin/env bash
# OpenTrail small-region end-to-end pipeline (Phase 0).
#
# Stages:
#   1. Download a small OSM PBF region extract (Geofabrik) and verify its
#      published .md5 checksum before using it.
#   2. Build base.pmtiles vector basemap via build_base.sh (Planetiler in
#      Docker, hiking profile, digest-pinned image).
#   3. Build trails.otg trail-snapping graph with the local Rust CLI.
#   3b. Build catalog.sqlite offline trail catalog with the local Rust CLI.
#   4. Inspect the trail graph.
#   5. keygen + sign-manifest + verify-manifest (Ed25519-signed pack manifest).
#
# Dependencies: docker, rust/cargo (with this repo's toolchain), curl, md5sum.
#
# Configuration (env):
#   OSM_REGION  Geofabrik region path.
#               Default: north-america/us/district-of-columbia-latest.osm.pbf
#               Other fast options: north-america/us/rhode-island-latest.osm.pbf
#   OUT_DIR     Output directory. Default: <repo>/pipeline/out (gitignored).

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
OUT_DIR="${OUT_DIR:-$REPO_ROOT/pipeline/out}"
OSM_REGION="${OSM_REGION:-north-america/us/district-of-columbia-latest.osm.pbf}"

REGION_URL="https://download.geofabrik.de/${OSM_REGION}"
REGION_NAME="$(basename "$OSM_REGION" -latest.osm.pbf)"

PBF="$OUT_DIR/${REGION_NAME}.osm.pbf"
PMTILES="$OUT_DIR/base.pmtiles"
OTG="$OUT_DIR/${REGION_NAME}-trails.otg"
MANIFEST="$OUT_DIR/manifest.json"
KEYS_DIR="$OUT_DIR/keys"

mkdir -p "$OUT_DIR"

echo "== Stage 1: OSM PBF extract ($OSM_REGION) =="
if [ ! -f "$PBF" ]; then
  echo "downloading $REGION_URL"
  curl -fL --retry 3 -o "$PBF" "$REGION_URL"
  # Verify the extract against Geofabrik's published .md5 before using it.
  curl -fL --retry 3 -o "$PBF.md5" "${REGION_URL}.md5"
  (cd "$OUT_DIR" && md5sum -c "$(basename "$PBF").md5")
else
  echo "using cached $PBF (already checksum-verified when downloaded)"
fi

echo "== Stage 2: Planetiler vector basemap -> base.pmtiles =="
"$REPO_ROOT/pipeline/scripts/build_base.sh" --input "$PBF" --output "$PMTILES"

echo "== Stage 3: Rust CLI -> trails.otg =="
cargo run --release -p opentrail-pipeline -- build-otg \
  --input "$PBF" \
  --output "$OTG"

echo "== Stage 3b: Rust CLI -> catalog.sqlite (trail catalog) =="
cargo run --release -p opentrail-pipeline -- build-catalog \
  --input "$PBF" \
  --output "$OUT_DIR/catalog.sqlite"

echo "== Stage 4: inspect trail graph =="
cargo run --release -p opentrail-pipeline -- inspect-otg \
  --input "$OTG"

echo "== Stage 5: signed pack manifest =="
if [ ! -f "$KEYS_DIR/opentrail-signing-key" ]; then
  cargo run --release -p opentrail-pipeline -- keygen --out-dir "$KEYS_DIR"
fi
cargo run --release -p opentrail-pipeline -- sign-manifest \
  --packs-dir "$OUT_DIR" \
  --region "$REGION_NAME" \
  --mirror "https://mirror.example.com/opentrail/${REGION_NAME}" \
  --private-key "$KEYS_DIR/opentrail-signing-key" \
  --output "$MANIFEST"
cargo run --release -p opentrail-pipeline -- verify-manifest \
  --manifest "$MANIFEST" \
  --public-key "$KEYS_DIR/opentrail-signing-key.pub"

echo
echo "Done. Artifacts in $OUT_DIR:"
echo "  $PMTILES        (vector basemap, PMTiles)"
echo "  $OTG            (trail-snapping graph)"
echo "  $OUT_DIR/catalog.sqlite (offline trail catalog)"
echo "  $MANIFEST       (Ed25519-signed manifest)"
echo "  $KEYS_DIR       (DO NOT COMMIT - private signing key)"
