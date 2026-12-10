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
#   TIPPECANOE_COMMIT Upstream commit to build (pinned; the Dockerfile also
#                     pins the debian:bookworm-slim base image by digest).
#   LAND_PROPERTIES   Comma-separated GeoJSON properties to keep. Default:
#                     "unit_name,unit_id,agency,type,manager,management_type,ownership_type,gap_status"
#
# Property names the app reads (app/flutter/lib/lands/land_regulations.dart):
#   agency id:  `agency`, `agency_id`, `type`, `mgrs_type`, `own_type`
#   unit name:  `unit_name`, `unit`, `name`, `park_name`, `forest_name`
#
# **What the app consumes:** `unit_name` (the unit's display name) and
# `agency` — whose values must be the agency ids from
# `pipeline/rules/us-public-lands-v1.json` (`blm`, `usfs`, `usfs-wilderness`,
# `nps`, `state-parks`, `city-county-open-space`), because the tap lookup
# reads `agency` first and joins it against that ruleset. The other keys in
# the two lookup chains above are only fallbacks; PAD-US source columns
# never contain ruleset ids, so `agency` must be *normalized* (not just
# renamed) before the file reaches this script.
#
# Tippecanoe can only *include* properties, not rename them, so raw PAD-US
# GeoJSON must be renamed to the app's property names first.
#
# PAD-US 4.1 column mapping (also accept PAD-US 3.0 names `Unit_Nm/Mang_*`):
#
#   PAD-US 4.1 column  -> app property   notes
#   Unit_Nm            -> unit_name      the unit name shown on tap
#   P_ID / PADUS_ID    -> unit_id        source unit id (kept for provenance)
#   Mang_Type          -> mgrs_type      manager type code (USFS/NPS/BLM/...)
#   Mang_Name          -> manager        manager name (kept for display/debug)
#   Own_Type           -> own_type       owner type
#   Des_Tp             -> des_tp         designation type; WA = wilderness
#   Loc_Mang           -> loc_mang       local manager (counties/cities)
#
# The `agency` property MUST be a ruleset agency id (not a raw PAD-US name).
# Map PAD-US 4.1 manager type codes (`Mang_Type`) to ruleset ids:
#   USFS -> usfs (or usfs-wilderness when Des_Tp == "WA")
#   NPS  -> nps
#   BLM  -> blm
#   SPR  -> state-parks (state park/rec; closest existing id)
#   SFW  -> state-parks (state fish & wildlife; closest existing id)
#   CNTY -> city-county-open-space
#   CITY -> city-county-open-space
#   REG  -> city-county-open-space (regional/local district; closest existing)
#   NGO  -> city-county-open-space (local land trust preserve; closest existing)
#   PVT  -> NO_SENSIBLE_MATCH (private; do not emit as public agency)
#   SLB  -> NO_SENSIBLE_MATCH (state land board; not park/open-space ruleset)
#   TRIB -> NO_SENSIBLE_MATCH (tribal; not in ruleset)
#
# Any code not mapped above falls through unchanged and will not match tap
# rules; report unmapped values.
#
# Example PAD-US 4.1 normalize with jq (produces `agency` + keeps unit_name):
#
#   jq -c '.features |= map(.properties |= (
#         . as $p
#         | {
#             unit_name: ($p.Unit_Nm // $p.unit_name // ""),
#             unit_id:   ($p.P_ID // $p.PADUS_ID // ""),
#             mgrs_type: ($p.Mang_Type // $p.Mang_Typ // ""),
#             manager:   ($p.Mang_Name // $p.Mang_Nm // ""),
#             own_type:  ($p.Own_Type // $p.Own_Typ // ""),
#             des_tp:    ($p.Des_Tp // ""),
#             loc_mang:  ($p.Loc_Mang // ""),
#             agency: (
#               if (($p.Des_Tp // "") == "WA") then "usfs-wilderness"
#               else (($p.Mang_Type // $p.Mang_Typ // "") as $t |
#                 if   $t == "USFS" then "usfs"
#                 elif $t == "NPS"  then "nps"
#                 elif $t == "BLM"  then "blm"
#                 elif $t == "SPR" or $t == "SFW" then "state-parks"
#                 elif $t == "CNTY" or $t == "CITY" or $t == "REG" or $t == "NGO" then "city-county-open-space"
#                 else $t end)
#               end)
#           }))' padus41.geojson > padus41-normalized.geojson
#   ./pipeline/scripts/build_lands.sh --input padus41-normalized.geojson \
#       --output out/lands.pmtiles
#
# (For shapefile inputs, do the equivalent with ogr2ogr SQL selecting
# `Unit_Nm AS unit_name, Mang_Type AS mgrs_type, Mang_Name AS manager, ...`
# then normalize `agency` with a small script before Tippecanoe.)

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TIPPECANOE_IMAGE="${TIPPECANOE_IMAGE:-opentrail/tippecanoe:2.79.0}"
TIPPECANOE_COMMIT="${TIPPECANOE_COMMIT:-68ab8dcc229f95b8b25877697d5e8d66783af503}"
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
  echo "== Building Tippecanoe image ($TIPPECANOE_IMAGE, felt/tippecanoe $TIPPECANOE_COMMIT) =="
  docker build -t "$TIPPECANOE_IMAGE" \
    --build-arg "TIPPECANOE_COMMIT=$TIPPECANOE_COMMIT" \
    -f "$DOCKERFILE" "$(dirname "$DOCKERFILE")"
fi

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

# Mount each input's own directory read-only so shapefile sidecars
# (.dbf/.shx/.prj) travel with the geometry, and untrusted GeoJSON can
# never modify the source directory.
MOUNTS=()
CONTAINER_INPUTS=()
i=0
for f in "${INPUTS[@]}"; do
  f="$(cd "$(dirname "$f")" && pwd)/$(basename "$f")"
  i=$((i + 1))
  MOUNTS+=(-v "$(dirname "$f"):/data/in-$i:ro")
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
