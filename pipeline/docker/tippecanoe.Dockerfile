# Tippecanoe 2.x (felt/tippecanoe, the maintained fork) built from source.
#
# There is no official prebuilt Tippecanoe image (the `ghcr.io/mapbox/tippecanoe`
# image does not exist, and the Docker Hub images are frozen on tippecanoe 1.x,
# which cannot write PMTiles). This image is built once and cached by
# `build_lands.sh`; override with TIPPECANOE_COMMIT to build a different
# revision.
#
# The Tippecanoe revision and the base image are pinned: the commit hash
# corresponding to tag 2.79.0 (verified with `git ls-remote
# https://github.com/felt/tippecanoe.git refs/tags/2.79.0`), and the
# debian:bookworm-slim digest as published on 2026-12-09.
#
# Build:
#   docker build -t opentrail/tippecanoe:2.79.0 \
#     -f pipeline/docker/tippecanoe.Dockerfile pipeline/docker

FROM debian:bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e AS build

ARG TIPPECANOE_COMMIT=68ab8dcc229f95b8b25877697d5e8d66783af503

RUN apt-get update \
  && apt-get install -y --no-install-recommends \
       build-essential ca-certificates git libsqlite3-dev zlib1g-dev \
  && rm -rf /var/lib/apt/lists/*

RUN git init /tmp/tippecanoe \
  && git -C /tmp/tippecanoe remote add origin https://github.com/felt/tippecanoe.git \
  && git -C /tmp/tippecanoe fetch --depth 1 origin "${TIPPECANOE_COMMIT}" \
  && git -C /tmp/tippecanoe checkout --detach FETCH_HEAD \
  && make -C /tmp/tippecanoe -j"$(nproc)" \
  && make -C /tmp/tippecanoe install

FROM debian:bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e

RUN apt-get update \
  && apt-get install -y --no-install-recommends libsqlite3-0 zlib1g \
  && rm -rf /var/lib/apt/lists/*

COPY --from=build /usr/local/bin/tippecanoe* /usr/local/bin/
COPY --from=build /usr/local/bin/tile-join /usr/local/bin/

ENTRYPOINT ["tippecanoe"]
