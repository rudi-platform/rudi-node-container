#!/bin/bash
# Data/layout migration (container). Phases: pre-analysis, analysis/plan, backup, migrate, conclusion.
# State: /data/db/.rudi_db_migration_state.json
set -o nounset

source /etc/profile.d/10-rudi.sh

ROOT_DIR=$(dirname "$(readlink -f "$0")")
cd "${ROOT_DIR}" || error "installation directory not found"
source "${ROOT_DIR}/env-rudi.sh"
source "${ROOT_DIR}/env-db.sh"
[ -f "${ROOT_DIR}/env-catalog.sh" ] && source "${ROOT_DIR}/env-catalog.sh" 2>/dev/null || true

STATE_FILE="${DB_DIR}/.rudi_db_migration_state.json"
BACKUP_DIR_EFFECTIVE="${BACKUP_DIR}"

log_msg "Data layout migration (pre-check)"

# Resolve auto flag: RUDI_MIGRATION_AUTO true/false; if unset -> CATALOG_MIGRATION_ACTIVE
resolve_auto_migrate() {
    local v="${RUDI_MIGRATION_AUTO:-}"
    if [ -n "${v}" ]; then
        case "${v,,}" in
            true|1|yes|on) echo "true"; return ;;
            false|0|no|off) echo "false"; return ;;
        esac
    fi
    case "${CATALOG_MIGRATION_ACTIVE,,}" in
        true|1|yes|on) echo "true"; return ;;
        *) echo "false"; return ;;
    esac
}

is_local_mongo() {
    local m="${MONGODB:-}"
    local c="${CATALOG_DB_URI:-}"
    case "${m}" in
        mongodb://localhost*|mongodb://127.0.0.1*) return 0 ;;
    esac
    case "${c}" in
        mongodb://localhost*|mongodb://127.0.0.1*) return 0 ;;
    esac
    return 1
}

write_state() {
    local status="$1"
    local note="$2"
    local ts
    ts=$(date -Iseconds 2>/dev/null || date)
    mkdir -p "$(dirname "${STATE_FILE}")" 2>/dev/null || true
    cat >"${STATE_FILE}" <<EOF
{
  "timestamp": "${ts}",
  "status": "${status}",
  "note": "${note}",
  "contact_support": "${CONTACT_SUPPORT}"
}
EOF
}

fail_report() {
    local step="$1"
    local detail="$2"
    local attempted="$3"
    local succeeded="$4"
    local backups="${5:-none}"
    local paths="${6:-${DB_DIR}}"
    echo "" >&2
    echo "DATA LAYOUT MIGRATION FAILED" >&2
    echo "CONTACT_SUPPORT: ${CONTACT_SUPPORT}" >&2
    echo "What was attempted: ${attempted}" >&2
    echo "Succeeded: ${succeeded}" >&2
    echo "Failed at: ${step} — ${detail}" >&2
    echo "Paths involved: ${paths}" >&2
    echo "Backups/artifacts: ${backups}" >&2
    echo "Important: Do NOT relaunch the old Mongo 4.0 image/config to recover. Use backups and contact support with logs/paths." >&2
    write_state "failed" "failed at ${step}: ${detail}"
    exit 1
}

AUTO_MIGRATE=$(resolve_auto_migrate)
log_msg "RUDI_MIGRATION_AUTO resolved: ${AUTO_MIGRATE} (RUDI_MIGRATION_AUTO='${RUDI_MIGRATION_AUTO:-unset}', CATALOG_MIGRATION_ACTIVE='${CATALOG_MIGRATION_ACTIVE}')"

# Phase 1: pre-analysis
ATTEMPTED="phase1(pre-analysis)"
SUCCEEDED="none"
if [ -n "${DB_DATA_DIR+x}" ] && [ "${DB_DATA_DIR}" != "" ] && [ "${DB_DATA_DIR}" != "${DB_DIR}" ]; then
    log_msg "DB_DATA_DIR explicitly set (${DB_DATA_DIR}); skip mongo layout migration."
fi

# SQLite guard
SQLITE_MOVE_ALLOWED=true
if [ -n "${MANAGER_DB_DIR:-}" ] || [ -n "${MANAGER_DB_PATH:-}" ]; then
    SQLITE_MOVE_ALLOWED=false
    log_msg "MANAGER_DB_DIR/MANAGER_DB_PATH set; skip sqlite move."
fi

MONGO_NEEDS=false
SQLITE_NEEDS=false

# Detect mongo needs (only if local + DB_DATA_DIR default/unset behavior)
if is_local_mongo; then
    if [ -z "${DB_DATA_DIR+x}" ] || [ "${DB_DATA_DIR}" = "${DB_DIR}" ]; then
        # Check if already migrated to mongo/09
        if [ -d "${DB_DIR}/mongo/09" ] && [ -f "${STATE_FILE}" ]; then
            log_msg "mongo/09 present and state file exists; assume migrated."
        else
            # legacy: files directly in DB_DIR (WiredTiger.* etc.)
            if [ -f "${DB_DIR}/WiredTiger.turtle" ] || [ -f "${DB_DIR}/WiredTiger.wt" ] || [ -d "${DB_DIR}/journal" ] || [ -f "${DB_DIR}/mongod.lock" ]; then
                MONGO_NEEDS=true
                log_msg "Legacy mongo 4.x files detected in ${DB_DIR}."
            fi
        fi
    else
        log_msg "DB_DATA_DIR is custom (${DB_DATA_DIR}); skip mongo layout migration."
    fi
else
    log_msg "Mongo is not local (MONGODB/CATALOG_DB_URI); skip mongo layout migration."
fi

# Detect sqlite needs
if [ "${SQLITE_MOVE_ALLOWED}" = "true" ]; then
    if [ -f "${DB_DIR}/rudi_manager.db" ] && [ ! -f "${DB_DIR}/sqlite/rudi_manager.db" ]; then
        SQLITE_NEEDS=true
        log_msg "Legacy sqlite at ${DB_DIR}/rudi_manager.db needs move to ${DB_DIR}/sqlite/rudi_manager.db."
    elif [ -f "${DB_DIR}/rudi_manager.db" ] && [ -f "${DB_DIR}/sqlite/rudi_manager.db" ]; then
        fail_report "pre-analysis" "both ${DB_DIR}/rudi_manager.db and ${DB_DIR}/sqlite/rudi_manager.db exist (conflict)" "${ATTEMPTED}" "detection" "none" "${DB_DIR}"
    fi
fi

SUCCEEDED="detection(mongo_needs=${MONGO_NEEDS},sqlite_needs=${SQLITE_NEEDS})"

if [ "${MONGO_NEEDS}" = "false" ] && [ "${SQLITE_NEEDS}" = "false" ]; then
    log_msg "No data layout changes needed."
    write_state "skipped" "no changes needed"
    exit 0
fi

if [ "${AUTO_MIGRATE}" != "true" ]; then
    echo "" >&2
    echo "DATA LAYOUT MIGRATION REQUIRED (no changes applied)." >&2
    echo "CONTACT_SUPPORT: ${CONTACT_SUPPORT}" >&2
    echo "Needed: mongo_legacy_to_mongo09=${MONGO_NEEDS}, sqlite_move=${SQLITE_NEEDS}" >&2
    echo "Set RUDI_MIGRATION_AUTO=true (or CATALOG_MIGRATION_ACTIVE=true if unset) to apply. Backups will be written to ${BACKUP_DIR}." >&2
    echo "Refusing to start in an ambiguous state." >&2
    write_state "required" "migration required but auto disabled"
    exit 1
fi

# Phase 2: analysis/plan
ATTEMPTED="phase1+phase2(plan)"
SUCCEEDED="detection"
mkdir -p "${BACKUP_DIR_EFFECTIVE}" "${DB_DIR}/mongo/09/configdb" "${DB_DIR}/sqlite" || fail_report "plan" "mkdir failed" "${ATTEMPTED}" "${SUCCEEDED}" "none" "${DB_DIR},${BACKUP_DIR_EFFECTIVE}"

# Phase 3: backup
ATTEMPTED="phase1+phase2+phase3(backup)"
BACKUPS_DONE=""
if [ "${SQLITE_NEEDS}" = "true" ]; then
    TS=$(date +%Y%m%d_%H%M%S)
    SQLITE_BACKUP="${BACKUP_DIR_EFFECTIVE}/rudi_manager_pre_migration_${TS}.db"
    cp -p "${DB_DIR}/rudi_manager.db" "${SQLITE_BACKUP}" || fail_report "backup sqlite" "cp failed" "${ATTEMPTED}" "${SUCCEEDED}" "${BACKUPS_DONE}" "${DB_DIR}/rudi_manager.db"
    BACKUPS_DONE="${SQLITE_BACKUP}"
    SUCCEEDED="${SUCCEEDED};sqlite_backup:${SQLITE_BACKUP}"
fi

if [ "${MONGO_NEEDS}" = "true" ]; then
    TS=$(date +%Y%m%d_%H%M%S)
    MONGO_ARCHIVE="${BACKUP_DIR_EFFECTIVE}/db_archive_mongo4_${TS}.tar.gz"
    # Archive only mongo 4 files from DB_DIR root (exclude mongo/, sqlite/, state file)
    (cd "${DB_DIR}" && tar -czf "${MONGO_ARCHIVE}" --exclude='mongo' --exclude='sqlite' --exclude='.rudi_db_migration_state.json' .) || fail_report "backup mongo" "tar failed" "${ATTEMPTED}" "${SUCCEEDED}" "${BACKUPS_DONE}" "${DB_DIR}"
    tar -tzf "${MONGO_ARCHIVE}" >/dev/null 2>&1 || fail_report "backup mongo verify" "archive verify failed" "${ATTEMPTED}" "${SUCCEEDED}" "${BACKUPS_DONE},${MONGO_ARCHIVE}" "${MONGO_ARCHIVE}"
    BACKUPS_DONE="${BACKUPS_DONE},${MONGO_ARCHIVE}"
    SUCCEEDED="${SUCCEEDED};mongo_archive:${MONGO_ARCHIVE}"
fi

# Phase 4: migrate
ATTEMPTED="phase1-4(migrate)"
if [ "${SQLITE_NEEDS}" = "true" ]; then
    mv "${DB_DIR}/rudi_manager.db" "${DB_DIR}/sqlite/rudi_manager.db" || fail_report "migrate sqlite" "mv failed" "${ATTEMPTED}" "${SUCCEEDED}" "${BACKUPS_DONE}" "${DB_DIR}"
    chown rudiadm:rudi "${DB_DIR}/sqlite/rudi_manager.db" 2>/dev/null || true
    chmod 640 "${DB_DIR}/sqlite/rudi_manager.db" 2>/dev/null || true
    export MANAGER_DB_DIR="${DB_DIR}/sqlite"
    export MANAGER_DB_PATH="${MANAGER_DB_DIR}/rudi_manager.db"
    SUCCEEDED="${SUCCEEDED};sqlite_moved"
fi

if [ "${MONGO_NEEDS}" = "true" ]; then
    # Remove legacy mongo files from DB_DIR root (keep mongo/, sqlite/, state)
    find "${DB_DIR}" -maxdepth 1 -mindepth 1 \
        ! -name 'mongo' ! -name 'sqlite' ! -name '.rudi_db_migration_state.json' \
        -exec rm -rf {} + || fail_report "migrate mongo cleanup" "rm failed" "${ATTEMPTED}" "${SUCCEEDED}" "${BACKUPS_DONE}" "${DB_DIR}"
    mkdir -p "${DB_DIR}/mongo/09/configdb" || fail_report "migrate mongo mkdir" "mkdir failed" "${ATTEMPTED}" "${SUCCEEDED}" "${BACKUPS_DONE}" "${DB_DIR}/mongo/09"
    export DB_DATA_DIR="${DB_DIR}/mongo/09"
    SUCCEEDED="${SUCCEEDED};mongo_moved_to_${DB_DATA_DIR}"
fi

# Phase 5: conclusion
ATTEMPTED="phase1-5(conclusion)"
write_state "done" "migrated: mongo_needs=${MONGO_NEEDS}, sqlite_needs=${SQLITE_NEEDS}. backups=${BACKUPS_DONE}"
log_msg "Data layout migration done. Backups: ${BACKUPS_DONE}"
exit 0