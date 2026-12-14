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

# Grace period given to the apps to flush their DB dumps before being killed.
# Must stay below the container runtime stop timeout (podman --stop-timeout /
# compose stop_grace_period), otherwise the runtime SIGKILLs PID 1 mid-dump.
SHUTDOWN_TIMEOUT=${SHUTDOWN_TIMEOUT:-60}

allstop() {
    log_msg "Shutdown requested (dumps handled by apps on signal)..."

    # Stop logrotate watch if running (non-critical)
    if [ -n "${RUDI_LOGROTATE_WATCH_PID:-}" ]; then
        kill -TERM "${RUDI_LOGROTATE_WATCH_PID}" 2>/dev/null || true
    fi

    log_msg "Stopping apps gracefully..."
    for pid in ${PIDS}; do
        if [ -n "${MONGO_PID:-}" ] && [ "$pid" = "${MONGO_PID}" ]; then
            continue
        fi
        kill -TERM "$pid" 2>/dev/null || true
    done

    local waited=0
    while [ "$waited" -lt "${SHUTDOWN_TIMEOUT}" ]; do
        local alive=0
        for pid in ${PIDS}; do
            if [ -n "${MONGO_PID:-}" ] && [ "$pid" = "${MONGO_PID}" ]; then
                continue
            fi
            kill -0 "$pid" 2>/dev/null && alive=1
        done
        [ "$alive" -eq 0 ] && break
        sleep 1
        waited=$((waited + 1))
    done

    local forced=0
    for pid in ${PIDS}; do
        if [ -n "${MONGO_PID:-}" ] && [ "$pid" = "${MONGO_PID}" ]; then
            continue
        fi
        if kill -0 "$pid" 2>/dev/null; then
            log_msg "WARN: app PID ${pid} still alive after ${SHUTDOWN_TIMEOUT}s, forcing kill (its DB dump may be incomplete)"
            kill -KILL "$pid" 2>/dev/null || true
            forced=1
        fi
    done
    [ "$forced" -eq 1 ] && log_msg "WARN: some apps were force-killed. Increase SHUTDOWN_TIMEOUT and the runtime stop timeout if dumps are large."

    # Apps have exited (and dumped their DBs): now stop MongoDB gracefully.
    if [ "${ENABLE_DB:-true}" = "true" ] && [ -n "${MONGO_PID:-}" ]; then
        log_msg "Stopping MongoDB (PID ${MONGO_PID}) after apps shutdown..."
        kill -TERM "${MONGO_PID}" 2>/dev/null || true

        local mongo_waited=0
        while [ "${mongo_waited}" -lt 20 ] && kill -0 "${MONGO_PID}" 2>/dev/null; do
            sleep 1
            mongo_waited=$((mongo_waited + 1))
        done

        if kill -0 "${MONGO_PID}" 2>/dev/null; then
            log_msg "WARN: MongoDB PID ${MONGO_PID} still alive, forcing kill"
            kill -KILL "${MONGO_PID}" 2>/dev/null || true
        else
            log_msg "MongoDB stopped cleanly."
        fi
    fi
}

trap 'allstop' TERM INT

# Waiting for any process to exit
for pid in ${PIDS}; do
    wait "$pid" 2>/dev/null || true
done

#rm -rf /data/*
#su -l rudiadm /app/rudi-node/startup.sh &
