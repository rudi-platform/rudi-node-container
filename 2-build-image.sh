#!/bin/bash

# ./2-build-image.sh
# ==================================================================================================
# This script builds the container image with podman
# ==================================================================================================
set -euo pipefail
podman-context build

test -r ./install/.bashrc && source ./install/.bashrc
enable_script_logging

TIME_START=$(now_ms_int)

test -r ./rudinode-version && source ./rudinode-version
VERSION="${VERSION:-"unset"}"

test -r ./container-conf.sh && source ./container-conf.sh

# log_msg Cleaning podman images
# podman image prune -f

IMG_NAME="${IMG_NAME:-"rudinode"}"
read -r -a PLATFORMS <<<"${PLATFORMS:-linux/amd64 linux/arm64}"

# Enable BuildKit-style features like `RUN --mount=type=cache` (that uses npm cache)`
export DOCKER_BUILDKIT=1

# The DNS forwarder embedded in podman-machine (macOS) does not answer AAAA queries.
# musl-based images (node:*-alpine) then fail npm with "EAI_AGAIN" whenever a layer
# needs the network (npm install, lockfile bump, ...).
# Hand the host resolver to the build explicitly; override with BUILD_DNS=<ip>.
BUILD_DNS="${BUILD_DNS:-}"
if [ -z "$BUILD_DNS" ] && command -v scutil >/dev/null 2>&1; then
    # No early `exit` here: closing the pipe would SIGPIPE scutil and, with
    # `set -o pipefail`, abort the script.
    BUILD_DNS=$(scutil --dns | awk '/nameserver\[0\]/{if (!found) {print $3; found=1}}')
fi
log_msg "Build DNS: ${BUILD_DNS:-<default>}"

# Build and tag for each platform
for PLATFORM in "${PLATFORMS[@]}"; do
    PLATFORM_SANITIZED=$(echo "$PLATFORM" | tr '/' '-')
    TAG="${IMG_NAME}:${VERSION}-${PLATFORM_SANITIZED}"

    export PLATFORM_SANITIZED
    export CONTAINER_NAME="$TAG"
    export IMG_NAME_TAG="$TAG"
    export TARGETPLATFORM="$PLATFORM"

    # podman-compose has no `build.dns` key, but it forwards `--podman-build-args`
    # to `podman build` (shlex-split), which is where `--dns` has to go.
    PODMAN_BUILD_ARGS=""
    if [ -n "$BUILD_DNS" ]; then
        PODMAN_BUILD_ARGS="--dns $BUILD_DNS"
    fi

    log_msg "Building the image '$TAG' for platform '$TARGETPLATFORM'"
    podman-compose -f "${DOCKER_COMPOSE_CONF:-docker-compose-multip.yml}" \
        --podman-build-args "$PODMAN_BUILD_ARGS" build
done

log_msg "Images built"
echo
podman images
echo
echo "Execution time: $(time_spent_ms ${TIME_START})ms ($(basename "$0"))"
echo "At: $(date '+%Y-%m-%d %H:%M:%S %Z')"
