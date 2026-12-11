#!/bin/bash
# ==================================================================================================
# This script launches (in order):
# - MongoDB
# - RUDI Catalog
# - RUDI Storage
# - RUDI Manager: backend
# - RUDI Manager: frontend
# ==================================================================================================
set -o nounset

source /etc/profile.d/10-rudi.sh

ROOT_DIR=$(dirname $(readlink -f $0))
cd ${ROOT_DIR} || error "installation directly not found"
source ${ROOT_DIR}/git-rev.ini || error "Git revision file not found"

TIME_START=$(now_ms_int)
log_msg "Executing as user $(whoami)"

ENABLE_DB=${ENABLE_DB:-true}
ENABLE_CATALOG=${ENABLE_CATALOG:-true}
ENABLE_STORAGE=${ENABLE_STORAGE:-true}
ENABLE_MANAGER=${ENABLE_MANAGER:-true}

# Load base (global) config first
source ${ROOT_DIR}/env-rudi.sh

# Data/layout pre-analysis + migration (run before loading module envs that depend on paths)
if [ -f "${ROOT_DIR}/migrate-data-layout.sh" ]; then
    . "${ROOT_DIR}/migrate-data-layout.sh" || error "Data layout migration failed"
fi

# Load module configurations (after migration may have adjusted CATALOG_DB_DIR/MANAGER_DB_*)
${ENABLE_DB}      && log_msg "Launching Mongo env"   && . ${ROOT_DIR}/env-catalog-db.sh
${ENABLE_CATALOG} && log_msg "Launching Catalog env" && . ${ROOT_DIR}/env-catalog.sh
${ENABLE_STORAGE} && log_msg "Launching Storage env" && . ${ROOT_DIR}/env-storage.sh
${ENABLE_MANAGER} && log_msg "Launching Manager env" && . ${ROOT_DIR}/env-manager.sh

# Chek installations
log_msg "Checking Rudi prerequisites"
rudi_check
${ENABLE_DB}      && log_msg "Checking Mongo" && db_check
${ENABLE_CATALOG} && log_msg "Checking Catalog" && catalog_check
${ENABLE_STORAGE} && log_msg "Checking Storage" && storage_check
${ENABLE_MANAGER} && log_msg "Checking Manager" && manager_check

# Run services
PIDS=""

run_if_enabled() {
    local runner="$1"
    local enabled="$2"
    if [ "${enabled}" = "true" ]; then
        "${runner}" &
        PIDS="${PIDS} $!"
    fi
}

rudi_run
${ENABLE_DB}      && db_run
run_if_enabled catalog_run "${ENABLE_CATALOG}"
run_if_enabled storage_run "${ENABLE_STORAGE}"
run_if_enabled manager_run "${ENABLE_MANAGER}"

log_msg "Modules launched"
echo "Execution time for launching: $(time_spent_s "${TIME_START}")s ${ROOT_DIR}"
echo "At: $(date '+%Y-%m-%d %H:%M:%S %Z')"

allstop() {
    rudi_force_backup
    sleep 2
    for pid in $PIDS; do
        kill "$pid" 2>/dev/null
    done
}

trap 'rudi_force_backup' USR1 USR2
trap 'allstop' TERM INT

# Waiting for any process to exit
for pid in $PIDS; do
    wait $pid
done

#rm -rf /data/*
#su -l rudiadm /app/rudi-node/startup.sh &
