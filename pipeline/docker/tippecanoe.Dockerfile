# Tippecanoe 2.x (felt/tippecanoe, the maintained fork) built from source.
#
# There is no official prebuilt Tippecanoe image (the `ghcr.io/mapbox/tippecanoe`
# image does not exist, and the Docker Hub images are frozen on tippecanoe 1.x,
# which cannot write PMTiles). This image is built once and cached by
# `build_lands.sh`; override with TIPPECANOE_REF to pin a different release.
#
# Build:
#   docker build -t opentrail/tippecanoe:2.79.0 \
#     --build-arg TIPPECANOE_REF=2.79.0 \
#     -f pipeline/docker/tippecanoe.Dockerfile pipeline/docker

FROM debian:bookworm-slim AS build

ARG TIPPECANOE_REF=2.79.0

RUN apt-get update \
  && apt-get install -y --no-install-recommends \
       build-essential ca-certificates git libsqlite3-dev zlib1g-dev \
  && rm -rf /var/lib/apt/lists/*

RUN git clone --depth 1 --branch "${TIPPECANOE_REF}" \
      https://github.com/felt/tippecanoe.git /tmp/tippecanoe \
  && make -C /tmp/tippecanoe -j"$(nproc)" \
  && make -C /tmp/tippecanoe install

FROM debian:bookworm-slim

RUN apt-get update \
  && apt-get install -y --no-install-recommends libsqlite3-0 zlib1g \
  && rm -rf /var/lib/apt/lists/*

COPY --from=build /usr/local/bin/tippecanoe* /usr/local/bin/
COPY --from=build /usr/local/bin/tile-join /usr/local/bin/

ENTRYPOINT ["tippecanoe"]
