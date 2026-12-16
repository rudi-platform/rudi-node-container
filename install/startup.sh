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
MANAGER_PID=""
FALLBACK_PID=""
FALLBACK_STARTED=""
ENABLE_FALLBACK_LOG_SERVER=${ENABLE_FALLBACK_LOG_SERVER:-true}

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
if [ "${ENABLE_MANAGER}" = "true" ]; then
    manager_run &
    MANAGER_PID="$!"
    PIDS="${PIDS} ${MANAGER_PID}"
fi

log_msg "Modules launched"
echo "Execution time for launching: $(time_spent_s "${TIME_START}")s ${ROOT_DIR}"
echo "At: $(date '+%Y-%m-%d %H:%M:%S %Z')"

# Grace period given to the apps to flush their DB dumps before being killed.
# Must stay below the container runtime stop timeout (podman --stop-timeout /
# compose stop_grace_period), otherwise the runtime SIGKILLs PID 1 mid-dump.
SHUTDOWN_TIMEOUT=${SHUTDOWN_TIMEOUT:-60}

SHUTTING_DOWN=""

start_fallback_server() {
    if [ "${ENABLE_FALLBACK_LOG_SERVER}" != "true" ]; then
        return 0
    fi
    if [ -n "${FALLBACK_PID:-}" ] && kill -0 "${FALLBACK_PID}" 2>/dev/null; then
        return 0
    fi
    if [ "${FALLBACK_STARTED}" = "true" ]; then
        # avoid tight restart loops
        return 0
    fi
    log_msg "Manager is down/unavailable; starting fallback log server on port ${MANAGER_PORT:-3032} (prefix /${MANAGER_PREFIX:-manager})..."
    FALLBACK_STARTED="true"
    LOG_DIR="${LOG_DIR}" MANAGER_PORT="${MANAGER_PORT:-3032}" FALLBACK_PORT="${MANAGER_PORT:-3032}" MANAGER_PREFIX="${MANAGER_PREFIX:-manager}" \
        node "${ROOT_DIR}/fallback-log-server.js" &
    FALLBACK_PID="$!"
    log_msg "Fallback log server started (PID ${FALLBACK_PID})"
}

allstop() {
    SHUTTING_DOWN="true"
    log_msg "Shutdown requested (dumps handled by apps on signal)..."

    if [ -n "${FALLBACK_PID:-}" ] && kill -0 "${FALLBACK_PID}" 2>/dev/null; then
        kill -TERM "${FALLBACK_PID}" 2>/dev/null || true
    fi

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

# Monitor processes; if manager dies unexpectedly, start fallback log server.
while true; do
    if [ -n "${MANAGER_PID:-}" ]; then
        if ! kill -0 "${MANAGER_PID}" 2>/dev/null; then
            if [ "${SHUTTING_DOWN}" != "true" ]; then
                log_msg "WARN: Manager process (PID ${MANAGER_PID}) exited unexpectedly."
                start_fallback_server
            fi
            MANAGER_PID=""
        fi
    fi

    if [ "${SHUTTING_DOWN}" = "true" ]; then
        # wait for allstop to finish its work
        sleep 1
        break
    fi

    all_dead=true
    for pid in ${PIDS}; do
        if kill -0 "$pid" 2>/dev/null; then
            all_dead=false
            break
        fi
    done
    # If manager was enabled and is now being replaced by fallback, don't exit the container loop immediately
    if [ "${all_dead}" = "true" ]; then
        if [ "${ENABLE_MANAGER}" = "true" ] && [ "${ENABLE_FALLBACK_LOG_SERVER}" = "true" ] && [ "${FALLBACK_STARTED}" = "true" ]; then
            log_msg "All primary processes stopped; fallback log server remains available (PID ${FALLBACK_PID:-unknown})."
            # keep running so fallback serves logs until container is stopped
            sleep 5
            continue
        fi
        break
    fi
    sleep 2
done

# If fallback is still running, wait on it indirectly by sleeping; container stop will kill it via allstop/trap in practice
if [ -n "${FALLBACK_PID:-}" ] && kill -0 "${FALLBACK_PID}" 2>/dev/null; then
    log_msg "Container main loop ended; fallback log server still running (PID ${FALLBACK_PID}). Waiting..."
    wait "${FALLBACK_PID}" 2>/dev/null || true
fi

#rm -rf /data/*
#su -l rudiadm /app/rudi-node/startup.sh &
