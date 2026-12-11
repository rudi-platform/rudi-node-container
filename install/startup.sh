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
    log_msg "Shutdown requested: stopping apps gracefully..."
    for pid in ${PIDS}; do
        kill -TERM "$pid" 2>/dev/null || true
    done

    # Wait up to ~20s for app PIDs to exit
    local waited=0
    while [ "$waited" -lt 20 ]; do
        local alive=0
        for pid in ${PIDS}; do
            kill -0 "$pid" 2>/dev/null && alive=1
        done
        [ "$alive" -eq 0 ] && break
        sleep 1
        waited=$((waited + 1))
    done

    # Force kill any remaining app PIDs
    for pid in ${PIDS}; do
        kill -KILL "$pid" 2>/dev/null || true
    done

    # Stop logrotate watch if running
    if [ -n "${RUDI_LOGROTATE_WATCH_PID:-}" ]; then
        kill -TERM "${RUDI_LOGROTATE_WATCH_PID}" 2>/dev/null || true
    fi

    # Controlled dumps (Mongo up) if DB is enabled
    if [ "${ENABLE_DB:-true}" = "true" ]; then
        log_msg "Running controlled shutdown dumps..."

        if [ "${ENABLE_STORAGE:-true}" = "true" ] && [ -n "${STORAGE_DB_URI:-}" ] && [ -n "${STORAGE_DB_DUMP_PATH:-}" ]; then
            mkdir -p "$(dirname "${STORAGE_DB_DUMP_PATH}")" || true
            log_msg "Dumping Storage Mongo to ${STORAGE_DB_DUMP_PATH}"
            mongodump --uri "${STORAGE_DB_URI}" --archive="${STORAGE_DB_DUMP_PATH}" --gzip || log_msg "WARN: Storage mongodump failed"
        fi
        if [ "${ENABLE_CATALOG:-true}" = "true" ] && [ -n "${RUDI_CATALOG_DB_URI:-}" ] && [ -n "${CATALOG_DB_DUMP_PATH:-}" ]; then
            mkdir -p "$(dirname "${CATALOG_DB_DUMP_PATH}")" || true
            log_msg "Dumping Catalog Mongo to ${CATALOG_DB_DUMP_PATH}"
            mongodump --forceTableScan --gzip --archive="${CATALOG_DB_DUMP_PATH}" --uri "${RUDI_CATALOG_DB_URI}" || log_msg "WARN: Catalog mongodump failed"
        fi
        if [ "${ENABLE_MANAGER:-true}" = "true" ] && [ -n "${MANAGER_DB_PATH:-}" ] && [ -n "${MANAGER_DUMP_PATH:-}" ]; then
            mkdir -p "$(dirname "${MANAGER_DUMP_PATH}")" || true
            log_msg "Dumping Manager SQLite to ${MANAGER_DUMP_PATH}"
            sqlite3 "${MANAGER_DB_PATH}" ".backup '${MANAGER_DUMP_PATH}'" || log_msg "WARN: Manager sqlite backup failed"
        fi
    fi

    # Stop Mongo if it was started by this script (best effort)
    if [ "${ENABLE_DB:-true}" = "true" ]; then
        log_msg "Stopping MongoDB..."
        # Try to stop mongod processes started in this session
        pkill -TERM mongod 2>/dev/null || true
        sleep 2
        pkill -KILL mongod 2>/dev/null || true
    fi
}

trap 'allstop' TERM INT

# Waiting for any process to exit
for pid in ${PIDS}; do
    wait "$pid" 2>/dev/null || true
done

#rm -rf /data/*
#su -l rudiadm /app/rudi-node/startup.sh &
