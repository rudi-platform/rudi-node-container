#!/bin/bash

# ==================================================================================================
# This script runs the local container image with podman
# ==================================================================================================

test -r ./install/.bashrc && . ./install/.bashrc
TIME_START=$(now_ms_int)

export CATALOG_DB_DUMP_PATH=/data/media/zone_db/keolis.mongo
export CATALOG_DB_NAME=rudiapi
export INSTALL_DIR="$(pwd)"
export CATALOG_MIGRATION_ACTIVE=true
export RUDI_MIGRATION_AUTO=true

enable_script_logging
podman-context build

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
podman stop --time 90 "$CNTNR_NAME" 2>/dev/null
podman rm "$CNTNR_NAME" 2>/dev/null

# This is the install folder, you can set your own
INSTALL_DIR="${INSTALL_DIR:-"$HOME/rudinode"}"
# The image inherits the base image's VOLUME /data/db /data/configdb: the runtime
# needs those mount points to already exist inside the bind-mounted data dir.
log_msg "Creating backups dir at '$INSTALL_DIR/data/backups'"
mkdir -p "$INSTALL_DIR/data/backups" && cd "$INSTALL_DIR"

# Here you can specify the name of the catalog DB
CATALOG_DB_NAME="${CATALOG_DB_NAME:-rudi_catalog}"
CATALOG_MIGRATION_ACTIVE=${CATALOG_MIGRATION_ACTIVE:-true}
RUDI_MIGRATION_AUTO=${RUDI_MIGRATION_AUTO:-true}

db_dump_flag=""
[ -z ${CATALOG_DB_DUMP_PATH+x} ] || { db_dump_flag="-e CATALOG_DB_DUMP_PATH=${CATALOG_DB_DUMP_PATH}"; }

[ -z ${CATALOG_PREFIX+x} ] && CATALOG_PREFIX="catalog"
[ -z ${STORAGE_PREFIX+x} ] && STORAGE_PREFIX="storage"
[ -z ${MANAGER_PREFIX+x} ] && MANAGER_PREFIX="manager"

NODE_PUBLIC_URL="http://localhost"

# EXT_CATALOG_DB_URL=${EXT_CATALOG_DB_URL:-"mongodb://host.containers.internal:27017"}

# With an external DB, disable the in-container mongod: it cannot start on podman
# VM kernels 6.19-7.0.13 (SERVER-121912), so db_run would stall 60s then fail.
db_flag=""
publish_db="--publish 27017:27017"
[ -z ${EXT_CATALOG_DB_URL+x} ] || {
    db_flag="-e RUDI_CATALOG_DB_URI=${EXT_CATALOG_DB_URL} -e ENABLE_DB=false"
    publish_db=""
}
# log_msg "DB flag:" $db_flag

RUDINODE_IMG="${IMG_NAME}:${VERSION}-linux-arm64"
log_msg "Launching the RUDI node ${RUDINODE_IMG} in dir ${INSTALL_DIR}"

podman run --rm -it \
    --stop-timeout 90 \
    --name "$CNTNR_NAME" \
    --volume "$INSTALL_DIR/data:/data" \
    --volume "$INSTALL_DIR/data/db:/data/db" \
    --publish 3030:3030 \
    --publish 3031:3031 \
    --publish 3032:3032 \
    -e CATALOG_PREFIX=$CATALOG_PREFIX \
    -e STORAGE_PREFIX=$STORAGE_PREFIX \
    -e MANAGER_PREFIX=$MANAGER_PREFIX \
    -e NODE_PUBLIC_URL=$NODE_PUBLIC_URL \
    -e RUDI_MIGRATION_AUTO=$RUDI_MIGRATION_AUTO \
    -e CATALOG_MIGRATION_ACTIVE=$CATALOG_MIGRATION_ACTIVE \
    -e "TAG=${VERSION:-dev}" \
    -e "VERSION=${VERSION}" \
    ${db_dump_flag} \
    -e CATALOG_DB_NAME=$CATALOG_DB_NAME \
    -e LOG_DIR=/data/logs \
    -e SU=$SU \
    --pull=never \
    "${RUDINODE_IMG}"
# $REGISTRY/$LATEST
# ${db_flag} \
