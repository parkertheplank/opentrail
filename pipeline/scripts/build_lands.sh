#!/usr/bin/env bash
# Build the public-lands overlay: PAD-US (+ optional BLM SMA) GeoJSON or
# shapefile inputs -> lands.pmtiles with Tippecanoe in Docker.
#
# Layer name is `public-lands`; kept properties include the agency/type, the
# unit name, and the source unit id so the app's tap-to-inspect panel can show
# "who manages this land".
#
# Requires Docker. There is no official prebuilt Tippecanoe image (the
# `ghcr.io/mapbox/tippecanoe` image does not exist, and the Docker Hub images
# are frozen on Tippecanoe 1.x, which cannot write PMTiles), so the first run
# builds the maintained felt/tippecanoe 2.x from source inside Docker
# (pipeline/docker/tippecanoe.Dockerfile); Docker caches the image afterwards.
#
# Usage:
#   ./pipeline/scripts/build_lands.sh --input pad-us.geojson \
#       [--input blm-sma.geojson ...] --output out/lands.pmtiles
#
# Configuration (env):
#   TIPPECANOE_IMAGE  Image to run. Default: opentrail/tippecanoe:2.79.0
#                     (built locally on first use; point this at any
#                     Tippecanoe >= 2.x image to skip the build).
#   TIPPECANOE_REF    Upstream tag to build. Default: 2.79.0.
#   LAND_PROPERTIES   Comma-separated GeoJSON properties to keep. Default:
#                     "unit_name,unit_id,agency,type,manager,management_type,ownership_type,gap_status"
#                     For raw PAD-US GeoJSON, override with the upstream field
#                     names, e.g.
#                     "Unit_Nm,P_ID,Mang_Nm,Mang_Typ,Own_Nm,Own_Typ,GAP_Sts".

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TIPPECANOE_IMAGE="${TIPPECANOE_IMAGE:-opentrail/tippecanoe:2.79.0}"
TIPPECANOE_REF="${TIPPECANOE_REF:-2.79.0}"
LAND_PROPERTIES="${LAND_PROPERTIES:-unit_name,unit_id,agency,type,manager,management_type,ownership_type,gap_status}"
DOCKERFILE="$REPO_ROOT/pipeline/docker/tippecanoe.Dockerfile"

usage() {
  echo "usage: $0 --input <lands.geojson|lands.shp> [--input ...] --output <lands.pmtiles>" >&2
  exit 2
}

INPUTS=()
OUTPUT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --input) INPUTS+=("${2:-}"); shift 2 ;;
    --output) OUTPUT="${2:-}"; shift 2 ;;
    *) usage ;;
  esac
done
[ "${#INPUTS[@]}" -ge 1 ] && [ -n "$OUTPUT" ] || usage
for f in "${INPUTS[@]}"; do
  [ -f "$f" ] || { echo "error: input not found: $f" >&2; exit 1; }
done

# Build the Tippecanoe image once; Docker caches it for later runs.
if ! docker image inspect "$TIPPECANOE_IMAGE" >/dev/null 2>&1; then
  echo "== Building Tippecanoe image ($TIPPECANOE_IMAGE, felt/tippecanoe $TIPPECANOE_REF) =="
  docker build -t "$TIPPECANOE_IMAGE" \
    --build-arg "TIPPECANOE_REF=$TIPPECANOE_REF" \
    -f "$DOCKERFILE" "$(dirname "$DOCKERFILE")"
fi

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

# Mount each input's own directory so shapefile sidecars (.dbf/.shx/.prj)
# travel with the geometry.
MOUNTS=()
CONTAINER_INPUTS=()
i=0
for f in "${INPUTS[@]}"; do
  f="$(cd "$(dirname "$f")" && pwd)/$(basename "$f")"
  i=$((i + 1))
  MOUNTS+=(-v "$(dirname "$f"):/data/in-$i")
  CONTAINER_INPUTS+=("/data/in-$i/$(basename "$f")")
done

# -y/--include per property: keep only what the tap-to-inspect panel needs.
INCLUDE_ARGS=()
IFS=',' read -r -a PROPERTIES <<< "$LAND_PROPERTIES"
for p in "${PROPERTIES[@]}"; do
  p="$(echo "$p" | tr -d '[:space:]')"
  [ -n "$p" ] && INCLUDE_ARGS+=(--include="$p")
done

echo "== Tippecanoe -> lands.pmtiles =="
echo "   image: $TIPPECANOE_IMAGE"
echo "   inputs: ${INPUTS[*]}"
echo "   properties kept: $LAND_PROPERTIES"

mkdir -p "$(dirname "$OUTPUT")"

# Zoom 0-12 settings, tuned for dense ownership polygons (PAD-US):
#   -Z0 -z12 (minimum/maximum-zoom)   the zoom range the app uses.
#   -ad (drop-fraction-as-needed)     drop a fraction of features per zoom so
#                                     low-zoom tiles stay under the 500 KB
#                                     tile limit instead of failing.
#   -pg (no-tile-stats)               skip tilestats metadata; smaller archive,
#                                     nothing in the app reads it.
#   -l public-lands                   single layer for every input file.
#   -A                                attribution shown by the app's
#                                     data-and-licenses screen.
docker run --rm \
  -u "$(id -u):$(id -g)" \
  "${MOUNTS[@]}" \
  -v "$WORK_DIR":/data \
  "$TIPPECANOE_IMAGE" \
  --output=/data/lands.pmtiles \
  --layer=public-lands \
  --minimum-zoom=0 \
  --maximum-zoom=12 \
  --drop-fraction-as-needed \
  --no-tile-stats \
  --attribution='Public lands: USGS Protected Areas Database (PAD-US); BLM Surface Management Agency' \
  --name='OpenTrail public lands' \
  --force \
  "${INCLUDE_ARGS[@]}" \
  "${CONTAINER_INPUTS[@]}"

mv "$WORK_DIR/lands.pmtiles" "$OUTPUT"
echo "wrote $OUTPUT"
