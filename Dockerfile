# syntax=docker/dockerfile:1@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183

# Builds the Tailscale Kubernetes operator from an upstream release tag with
# the patches in patches/ applied. Everything else (toolchain, build tags,
# version stamps, base image, image layout) mirrors upstream's build_docker.sh.
#
#   docker build -t k8s-operator .
#   docker build --build-arg TS_VERSION=<upstream tag> -t k8s-operator .

# Upstream's base image for this release (DEFAULT_BASE in build_docker.sh).
# The workflow reads it from the upstream tag; this default is for local builds.
ARG BASE_IMAGE=tailscale/alpine-base:3.24

FROM --platform=$BUILDPLATFORM debian:stable-slim@sha256:cca278b81870b7181a348383880667206bd348c46de2d4aca3db9eb0ca94f873 AS build
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl git \
 && rm -rf /var/lib/apt/lists/*

# Upstream release tag to build. Renovate keeps this default on the newest
# stable release; the workflow passes the tag it is building.
ARG TS_VERSION=v1.106.7
WORKDIR /src
RUN git clone --quiet --depth 1 --branch "$TS_VERSION" https://github.com/tailscale/tailscale.git .

# If upstream changed the lines around the patch, it is merged from the release
# it was made for. Changes to the same lines are a conflict and fail the build.
COPY hack/patch.sh /work/hack/patch.sh
COPY patches/ /work/patches/
RUN /work/hack/patch.sh apply /src

# ./tool/go is upstream's wrapper: it downloads the exact Go toolchain that
# this upstream release is built with.
RUN --mount=type=cache,target=/root/.cache \
    --mount=type=cache,target=/root/go/pkg/mod \
    ./tool/go test ./k8s-operator/api-proxy/

ARG TARGETOS
ARG TARGETARCH
RUN --mount=type=cache,target=/root/.cache \
    --mount=type=cache,target=/root/go/pkg/mod \
    export PATH="$PWD/tool:$PATH" \
 && vars="$(./build_dist.sh shellvars)" \
 && eval "$vars" \
 && test -n "$VERSION_LONG" \
 && CGO_ENABLED=0 GOOS="$TARGETOS" GOARCH="$TARGETARCH" go build \
      -trimpath \
      -tags ts_kube,ts_package_container \
      -ldflags "-X tailscale.com/version.longStamp=${VERSION_LONG} -X tailscale.com/version.shortStamp=${VERSION_SHORT} -X tailscale.com/version.gitCommitStamp=${VERSION_GIT_HASH}" \
      -o /out/operator ./cmd/k8s-operator

FROM ${BASE_IMAGE}
COPY --from=build /out/operator /usr/local/bin/operator
CMD ["/usr/local/bin/operator"]
