#!/bin/bash

# ==================================================================================================
# This script runs the container image with podman
# ==================================================================================================

test -r ./install/.bashrc && . ./install/.bashrc
enable_script_logging
podman-context build

TIME_START=$(now_ms_int)

test -r ./rudinode-version && source ./rudinode-version
VERSION="${VERSION:-"unset"}"

# Write your own configuration in 'container-conf.sh' file
test -r ./container-conf.sh && source ./container-conf.sh


# REGISTRY=ghcr.io/rudi-platform
REGISTRY="${REGISTRY:-"registry.aqmo.org/public-rudi/public-packages"}"
PLATFORMS=${PLATFORMS:-("linux/amd64" "linux/arm64")}

IMG_NAME="${IMG_NAME:-"rudinode"}"
VERSIONED_NAME="${IMG_NAME}-${VERSION}"
LATEST="${IMG_NAME}:latest"

# SU=UE0gQWRtaW46RXgwOTktblZMYlMtNVNTZkxGWElsSk1fWENBWHdZb2Fya19UVjliM3U5YlhGMGZSZXU2QTJWRndXdllXZm9QT3NUSm5RUkxIbDRvUFA1R2dUTDllNGFRRnJyOVNGSE9QZ3JKS3dMOS0wNGJLRTBOS19WeWRXcGR5aDNlRV9n
SU="cnVkaW5vZGUgYWRtaW46R3dvRDFiTmt5N1F1ZjNrbG1NZVk3NUhnVFdtUDZsZFpzU0ZJLWJDY1NMVWI2MldKOTZkMlJRVDZlMTFUd0E0eGNzTDljSHVNSnFaSkh4eW1SZE1iemRhMUM5WU8yU3Q2QVJoMmhlZFN1UmpZWW5PcXZpbDFEWDJ4cDJqZTZ3"

# Here you can specify any name you want
LOCAL_IMG_NAME="${LOCAL_IMG_NAME:-$IMG_NAME}"

# Give the running container a name of your choice
CNTNR_NAME="${CNTNR_NAME:-$LOCAL_IMG_NAME}"

log_msg "Stopping the running instance in case it hadn't been stopped"
podman stop "$CNTNR_NAME" 2>/dev/null
podman rm "$CNTNR_NAME" 2>/dev/null

# This is the install folder, you can set your own
INSTALL_DIR="${INSTALL_DIR:-"$HOME/rudinode"}"
mkdir -p "$INSTALL_DIR/data/backups" "$INSTALL_DIR/data/db/sqlite" && cd "$INSTALL_DIR"

[ -z ${CATALOG_PREFIX+x} ] && CATALOG_PREFIX="catalog"
[ -z ${STORAGE_PREFIX+x} ] && STORAGE_PREFIX="storage"
[ -z ${MANAGER_PREFIX+x} ] && MANAGER_PREFIX="manager"

NODE_PUBLIC_URL="http://localhost"

EXT_MONGODB_URL="mongodb://host.containers.internal:27017"
# External DB: set MONGODB and ENABLE_DB=false; do NOT mount mongo data dirs (use either external DB or in-container mongo, not both).
db_flag=""
mongo_vols="--volume ./data/db/mongo/09:/data/db --volume ./data/db/mongo/09/configdb:/data/configdb"
if [ -n "${EXT_MONGODB_URL+x}" ]; then
    db_flag="-e MONGODB=${EXT_MONGODB_URL} -e ENABLE_DB=false"
    mongo_vols=""
else
    mkdir -p "$INSTALL_DIR/data/db/mongo/09/configdb"
fi

log_msg "Launching the RUDI node"

podman run --rm -it \
    --name "$CNTNR_NAME" \
    --volume ./data:/data \
    $mongo_vols \
    --publish 3030:3030 \
    --publish 3031:3031 \
    --publish 3032:3032 \
    -e CATALOG_PREFIX=$CATALOG_PREFIX \
    -e STORAGE_PREFIX=$STORAGE_PREFIX \
    -e MANAGER_PREFIX=$MANAGER_PREFIX \
    -e NODE_PUBLIC_URL=$NODE_PUBLIC_URL \
    -e TAG=${VERSION:-dev} \
    -e VERSION=${VERSION} \
    -e CATALOG_DB_NAME="rudi_catalog" \
    -e SU=$SU \
    ${db_flag} \
    $REGISTRY/$LATEST
