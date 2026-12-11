#!/usr/bin/env bash
# Build the OpenTrail vector basemap: OSM PBF → base.pmtiles (Planetiler).
#
# Uses a hiking-focused custom Planetiler profile
# (pipeline/planetiler/opentrail-hiking.yml) with standard CLI flags only.
# Requires Docker; nothing else needs to be installed.
#
# Usage:
#   ./pipeline/scripts/build_base.sh --input region.osm.pbf --output out/base.pmtiles \
#       [--minzoom 0] [--maxzoom 14] [--bounds minLon,minLat,maxLon,maxLat] \
#       [-- extra-planetiler-args...]
#
# Notes:
#   - Planetiler 0.11.2+ uses --minzoom/--maxzoom (NOT --min-zoom/--max-zoom).
#   - --bounds order is minLon,minLat,maxLon,maxLat (west,south,east,north).
#
# Configuration (env):
#   PLANETILER_IMAGE   Docker image. Default: ghcr.io/onthegomap/planetiler
#                      pinned to the 0.11.2 multi-arch image digest
#                      (resolved via the GHCR registry API; the tag itself can
#                      be moved, the digest cannot).
#   JAVA_TOOL_OPTIONS  JVM memory. Default: -Xmx4g

set -euo pipefail

PLANETILER_IMAGE="${PLANETILER_IMAGE:-ghcr.io/onthegomap/planetiler@sha256:8700aa6806247a3272fca820f99559ff3ec8b313bb54192edad9565c9880b3cc}"
JAVA_TOOL_OPTIONS="${JAVA_TOOL_OPTIONS:--Xmx4g}"
SCHEMA_HOST="$(cd "$(dirname "${BASH_SOURCE[0]}")/../planetiler" && pwd)/opentrail-hiking.yml"

usage() {
  echo "usage: $0 --input <file.osm.pbf> --output <base.pmtiles> [--minzoom N] [--maxzoom N] [--bounds minLon,minLat,maxLon,maxLat] [-- <extra planetiler args>]" >&2
  exit 2
}

INPUT=""
OUTPUT=""
MINZOOM="${MINZOOM:-0}"
MAXZOOM="${MAXZOOM:-12}"
BOUNDS=""
EXTRA_ARGS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --input) INPUT="${2:-}"; shift 2 ;;
    --output) OUTPUT="${2:-}"; shift 2 ;;
    --minzoom) MINZOOM="${2:-}"; shift 2 ;;
    --maxzoom) MAXZOOM="${2:-}"; shift 2 ;;
    --bounds) BOUNDS="${2:-}"; shift 2 ;;
    --bounds=*) BOUNDS="${1#*=}"; shift ;;
    --minzoom=*) MINZOOM="${1#*=}"; shift ;;
    --maxzoom=*) MAXZOOM="${1#*=}"; shift ;;
    --) shift; EXTRA_ARGS=("$@"); break ;;
    *) usage ;;
  esac
done
[ -n "$INPUT" ] && [ -n "$OUTPUT" ] || usage
[ -f "$INPUT" ] || { echo "error: input not found: $INPUT" >&2; exit 1; }
[ -f "$SCHEMA_HOST" ] || { echo "error: profile not found: $SCHEMA_HOST" >&2; exit 1; }

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

# Copy inputs under a fixed container path so the profile's --osm_path stays
# predictable; outputs are written back to the host afterwards.
cp "$INPUT" "$WORK_DIR/input.osm.pbf"

echo "== Planetiler custom hiking profile -> base.pmtiles =="
echo "   image: $PLANETILER_IMAGE"
echo "   input: $INPUT"
echo "   profile: pipeline/planetiler/opentrail-hiking.yml"
echo "   minzoom: $MINZOOM maxzoom: $MAXZOOM"
[ -n "$BOUNDS" ] && echo "   bounds: $BOUNDS"

mkdir -p "$(dirname "$OUTPUT")"

PLANETILER_ARGS=(
  custom
  --schema=/opentrail-hiking.yml
  --osm_path=/data/input.osm.pbf
  --output=/data/base.pmtiles
  --minzoom="$MINZOOM"
  --maxzoom="$MAXZOOM"
)
if [ -n "$BOUNDS" ]; then
  PLANETILER_ARGS+=(--bounds="$BOUNDS")
fi
if [ "${#EXTRA_ARGS[@]}" -gt 0 ]; then
  PLANETILER_ARGS+=("${EXTRA_ARGS[@]}")
fi

docker run --rm \
  -u "$(id -u):$(id -g)" \
  -e "JAVA_TOOL_OPTIONS=$JAVA_TOOL_OPTIONS" \
  -v "$WORK_DIR":/data \
  -v "$SCHEMA_HOST":/opentrail-hiking.yml:ro \
  "$PLANETILER_IMAGE" \
  "${PLANETILER_ARGS[@]}"

mv "$WORK_DIR/base.pmtiles" "$OUTPUT"
echo "wrote $OUTPUT"
