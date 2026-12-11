#!/bin/bash
# Data/layout migration (container). Phases: pre-analysis, analysis/plan, backup, migrate, conclusion.
# State: /data/db/.rudi_db_migration_state.json
set -o nounset

source /etc/profile.d/10-rudi.sh

ROOT_DIR=$(dirname "$(readlink -f "$0")")
cd "${ROOT_DIR}" || error "installation directory not found"
source "${ROOT_DIR}/env-rudi.sh"
source "${ROOT_DIR}/env-catalog-db.sh"
[ -f "${ROOT_DIR}/env-catalog.sh" ] && source "${ROOT_DIR}/env-catalog.sh" 2>/dev/null || true

DB_DIR="${DB_DIR:-/data/db}"
STATE_FILE="${DB_DIR}/.rudi_db_migration_state.json"
LEGACY_STATE_FILE="${DB_DIR}/mongo/09/.rudi_db_migration_state.json"
BACKUP_DIR_EFFECTIVE="${BACKUP_DIR}"

log_msg "State before layout migration in $DB_DIR"
ls -la "$DB_DIR"
echo

log_msg "State before layout migration in /data"
ls -la "/data"
echo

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
    local m="${RUDI_CATALOG_DB_URI:-}"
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
    return 1
}

AUTO_MIGRATE=$(resolve_auto_migrate)
log_msg "RUDI_MIGRATION_AUTO resolved: ${AUTO_MIGRATE} (RUDI_MIGRATION_AUTO='${RUDI_MIGRATION_AUTO:-unset}', CATALOG_MIGRATION_ACTIVE='${CATALOG_MIGRATION_ACTIVE}')"

log_msg "--- Phase 1: pre-analysis"
ATTEMPTED="phase1(pre-analysis)"
SUCCEEDED="none"

# SQLite: migrate legacy rudi_manager.db from DB_DIR root to DB_DIR/sqlite if present
SQLITE_MOVE_ALLOWED=true
if [ "${MANAGER_DB_EXPLICIT:-false}" = "true" ]; then
    SQLITE_MOVE_ALLOWED=false
    log_msg "MANAGER_DB_DIR/MANAGER_DB_PATH explicitly set by user; skip sqlite move."
fi
if [ "${SQLITE_MOVE_ALLOWED}" = "true" ]; then
    log_msg "SQLite move considered (legacy rudi_manager.db in ${DB_DIR} if present)."
fi

MONGO_NEEDS=false
SQLITE_NEEDS=false

# Detect mongo needs (only if local and CATALOG_DB_DIR not explicitly set by user)
if is_local_mongo; then
    if [ "${CATALOG_DB_DIR_EXPLICIT:-false}" = "true" ]; then
        log_msg "CATALOG_DB_DIR explicitly set by user; skip mongo layout migration."
    else
        # If legacy files exist in DB_DIR root, we must migrate (even if state says skipped/done in wrong context)
        if [ -f "${DB_DIR}/WiredTiger.turtle" ] || [ -f "${DB_DIR}/WiredTiger.wt" ] || [ -f "${DB_DIR}/WiredTiger" ] || [ -f "${DB_DIR}/mongod.lock" ] || [ -d "${DB_DIR}/journal" ] || [ -n "$(find "${DB_DIR}" -maxdepth 1 -name '*.wt' -print -quit 2>/dev/null)" ]; then
            MONGO_NEEDS=true
            log_msg "Legacy mongo 4.x files detected in ${DB_DIR} (forcing migration)."
        else
            # No legacy markers in root. If a previous state says done/skipped but layout is inconsistent, still be safe.
            if [ -f "${STATE_FILE}" ]; then
                if [ -d "${DB_DIR}/mongo/09" ]; then
                    log_msg "Migration state file exists and mongo/09 present; no legacy root files. Assuming handled."
                else
                    log_msg "Migration state file exists but mongo/09 missing and no legacy files; treating as no mongo migration needed (manual layout?)."
                fi
            elif [ -f "${LEGACY_STATE_FILE}" ]; then
                log_msg "Legacy state file exists at ${LEGACY_STATE_FILE}; assuming handled."
            elif [ -d "${DB_DIR}/mongo/09" ]; then
                # Heuristic for interrupted migration: mongo/09 exists (maybe only configdb) but no legacy in root visible.
                # If there are no mongo data files in mongo/09 and no state, and we see mongo/sqlite dirs created, this is ambiguous.
                if [ -z "$(find "${DB_DIR}/mongo/09" -maxdepth 1 -name 'WiredTiger*' -print -quit 2>/dev/null)" ] && [ -z "$(find "${DB_DIR}/mongo/09" -maxdepth 1 -name '*.wt' -print -quit 2>/dev/null)" ]; then
                    log_msg "WARN: mongo/09 present but appears empty of mongo data (only configdb?) and no legacy files in ${DB_DIR} root visible. This looks like an interrupted/partial migration state."
                    log_msg "WARN: If your legacy Mongo files are still in the host ${DB_DIR} root (outside this container view), the migration cannot see them. Ensure the volume mount gives the container the same files you edited on the host (avoid masking with nested mounts), then rerun."
                else
                    log_msg "mongo/09 exists with data files; no legacy root files and no state; assuming migrated."
                fi
            fi
        fi
    fi
else
    log_msg "Mongo is not local (RUDI_CATALOG_DB_URI/CATALOG_DB_URI); skip mongo layout migration."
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
    return 0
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

log_msg "--- Phase 2: analysis/plan"
ATTEMPTED="phase1+phase2(plan)"
SUCCEEDED="detection"
mkdir -p "${BACKUP_DIR_EFFECTIVE}" "${DB_DIR}/mongo/09" "${DB_DIR}/sqlite" || fail_report "plan" "mkdir failed" "${ATTEMPTED}" "${SUCCEEDED}" "none" "${DB_DIR},${BACKUP_DIR_EFFECTIVE}"

log_msg "--- Phase 3: backup"
ATTEMPTED="phase1+phase2+phase3(backup)"
BACKUPS_DONE=""
if [ "${SQLITE_NEEDS}" = "true" ]; then
    TS=$(date +%Y%m%d_%H%M%S)
    MANAGER_DB_BACKUP="${BACKUP_DIR_EFFECTIVE}/rudi_manager_pre_migration_${TS}.db"
    cp -p "${DB_DIR}/rudi_manager.db" "${MANAGER_DB_BACKUP}" || fail_report "backup sqlite" "cp failed" "${ATTEMPTED}" "${SUCCEEDED}" "${BACKUPS_DONE}" "${DB_DIR}/rudi_manager.db"
    BACKUPS_DONE="${MANAGER_DB_BACKUP}"
    SUCCEEDED="${SUCCEEDED};sqlite_backup:${MANAGER_DB_BACKUP}"
fi

if [ "${MONGO_NEEDS}" = "true" ]; then
    TS=$(date +%Y%m%d_%H%M%S)
    MONGO4_ARCHIVE="${BACKUP_DIR_EFFECTIVE}/db_archive_mongo4_${TS}.tar.gz"
    # Archive only mongo 4 files from DB_DIR root (exclude mongo/, sqlite/, state files)
    (cd "${DB_DIR}" && tar -czf "${MONGO4_ARCHIVE}" --exclude='mongo' --exclude='sqlite' --exclude='.rudi_db_migration_state.json' .) || fail_report "backup mongo" "tar failed" "${ATTEMPTED}" "${SUCCEEDED}" "${BACKUPS_DONE}" "${DB_DIR}"
    tar -tzf "${MONGO4_ARCHIVE}" >/dev/null 2>&1 || fail_report "backup mongo verify" "archive verify failed" "${ATTEMPTED}" "${SUCCEEDED}" "${BACKUPS_DONE},${MONGO4_ARCHIVE}" "${MONGO4_ARCHIVE}"
    BACKUPS_DONE="${BACKUPS_DONE},${MONGO4_ARCHIVE}"
    SUCCEEDED="${SUCCEEDED};mongo_archive:${MONGO4_ARCHIVE}"
fi

log_msg "--- Phase 4: migrate"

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
    # Remove legacy mongo files from DB_DIR root (keep mongo/, sqlite/, state files)
    find "${DB_DIR}" -maxdepth 1 -mindepth 1 \
        ! -name 'mongo' ! -name 'sqlite' ! -name '.rudi_db_migration_state.json' \
        -exec rm -rf {} + || fail_report "migrate mongo cleanup" "rm failed" "${ATTEMPTED}" "${SUCCEEDED}" "${BACKUPS_DONE}" "${DB_DIR}"
    mkdir -p "${DB_DIR}/mongo/09" || fail_report "migrate mongo mkdir" "mkdir failed" "${ATTEMPTED}" "${SUCCEEDED}" "${BACKUPS_DONE}" "${DB_DIR}/mongo/09"
    export CATALOG_DB_DIR="${DB_DIR}/mongo/09"
    SUCCEEDED="${SUCCEEDED};mongo_moved_to_${CATALOG_DB_DIR}"
fi

log_msg "--- Phase 5: conclusion"
ATTEMPTED="phase1-5(conclusion)"
# Remove obsolete/unused configdb folder under mongo/09 if present
if [ -d "${DB_DIR}/mongo/09/configdb" ]; then
    log_msg "Removing obsolete directory ${DB_DIR}/mongo/09/configdb (unused)."
    rm -rf "${DB_DIR}/mongo/09/configdb" || fail_report "cleanup configdb" "rm -rf failed" "${ATTEMPTED}" "${SUCCEEDED}" "${BACKUPS_DONE}" "${DB_DIR}/mongo/09/configdb"
fi
write_state "done" "migrated: mongo_needs=${MONGO_NEEDS}, sqlite_needs=${SQLITE_NEEDS}. backups=${BACKUPS_DONE}"
log_msg "Data layout migration done. Backups: ${BACKUPS_DONE}"
return 0
