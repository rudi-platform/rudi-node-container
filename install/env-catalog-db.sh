#
# From global configuration
ROOT_DIR=$(dirname "$(readlink -f "$0")")
source "${ROOT_DIR}/env-rudi.sh"

#
# Network options
DB_LISTEN_ALL=${DB_LISTEN_ALL:-false}

#
# DB Storage locations
CATALOG_DB_LOG_DIR=${CATALOG_DB_LOG_DIR:-${LOG_DIR}/db}
if [ -z "${CATALOG_DB_DIR_EXPLICIT+x}" ]; then
    if [ -n "${CATALOG_DB_DIR+x}" ]; then
        CATALOG_DB_DIR_EXPLICIT=true
    else
        CATALOG_DB_DIR_EXPLICIT=false
    fi
fi
CATALOG_DB_DIR=${CATALOG_DB_DIR:-${DB_DIR}/mongo/09}
export CATALOG_DB_DUMP_DIR=${CATALOG_DB_DUMP_DIR:-${MEDIA_DIR}/zone_db}

# Catalog Mongo dump target (Mongo9). Respect user choice:
# - if CATALOG_DB_DUMP_PATH is set, treat it as Mongo9 target (use as-is unless ends with '9'? spec says: if ends with 9 keep as-is).
# - else if DB_DUMP_PATH is set (legacy Mongo4, explicit), target is DB_DUMP_PATH + '9' (unless DB_DUMP_PATH already ends with '9').
if [ -n "${CATALOG_DB_DUMP_PATH:-}" ]; then
    CATALOG_DB_DUMP_TARGET="${CATALOG_DB_DUMP_PATH}"
elif [ -n "${DB_DUMP_PATH:-}" ]; then
    case "${DB_DUMP_PATH}" in
        *9) CATALOG_DB_DUMP_TARGET="${DB_DUMP_PATH}" ;;
        *)  CATALOG_DB_DUMP_TARGET="${DB_DUMP_PATH}9" ;;
    esac
else
    CATALOG_DB_DUMP_TARGET="${CATALOG_DB_DUMP_DIR}/catalog_db_${DB_PREFIX:-default}.mongo9"
fi
CATALOG_DB_DUMP_PATH="${CATALOG_DB_DUMP_TARGET}"
# Legacy Mongo4 dump path (explicit), if provided by user/prod
CATALOG_DB_LEGACY_DUMP_PATH="${DB_DUMP_PATH:-}"


# Restore sentinel (persistent, explicit): persistent marker for “already restored”
CATALOG_DB_RESTORE_MARKER="${CATALOG_DB_DIR}/.restore_done"

log_msg Init RUDI DB variables

#
# DB Management functions
is_db_alive() {
    ! ( netstat -ltn | grep -q ":$CATALOG_DB_PORT" ) # TODO:Rendre portable en fonction des bases de container.
}

#
# Waiting for MongoDB to be ready
db_wait()  {
    ITE=${DB_WAIT_MAX:-60}
    while [ "$ITE" -gt 0 ] && is_db_alive; do
        log_msg "waiting for MongoDB to initialize (${ITE})..."
        sleep 1
        ITE=$(($ITE - 1))
    done
    [ $ITE -eq 0 ] && return 1
    log_msg MongoDB is ready and listening
    # echo D port=$CATALOG_DB_PORT
    # echo D mongo version=$(mongod --version)
}

# Restore database from dump (authoritative restore)
db_restore()  {
    local db_dump_file="$1"

    # Ensure file exists and is readable
    [ -r "${db_dump_file}" ] || error "Restore file not readable: '${db_dump_file}'"

    # Wait for MongoDB to be alive before restoring
    db_wait || error "Cannot restore: MongoDB is not running"

    log_msg "Restoring database from '${db_dump_file}'"

    # Restoring a DB dumped with the following command
    # mongodump -d rudi_prod --excludeCollection logentries --archive=/data/dump/rudi_catalog_dump.gz --gzip
    mongorestore \
        --drop \
        --archive="${db_dump_file}" \
        --gzip ||
        error "Restauration failed from '${db_dump_file}'"

    # Mark that restore has been done (idempotent)
    touch "${CATALOG_DB_RESTORE_MARKER}"
    log_msg "Database restored successfully from '${db_dump_file}'"
}

db_check() {
    mkdir -p "${CATALOG_DB_DIR}" || error "Could not create '${CATALOG_DB_DIR}'"
    test -d "${CATALOG_DB_DIR}" -a -w "${CATALOG_DB_DIR}" || error "Could not access/write '${CATALOG_DB_DIR}'"
    chown rudiadm:rudi "${CATALOG_DB_DIR}" 2>/dev/null || true
    chmod 770 "${CATALOG_DB_DIR}" 2>/dev/null || true
    test -d "${CATALOG_DB_LOG_DIR}"  || mkdir -p "${CATALOG_DB_LOG_DIR}" || error "Could not create log folder '${CATALOG_DB_LOG_DIR}'"
    test -d "${CATALOG_DB_DUMP_DIR}" || mkdir -p "${CATALOG_DB_DUMP_DIR}" || error "Could not create DB dump folder '${CATALOG_DB_DUMP_DIR}'"

    # Logrotate: keep rotation hooks only; DB dumps are performed by orchestrated shutdown in startup.sh.
    cat >"${LOG_ROTATE_CONF}.d/rudi-db.conf"  <<EOF
${CATALOG_DB_DUMP_PATH} {
    missingok
    nocompress
    notifempty
}
EOF
}

db_run() {
    # Starting MongoDB in the background
    log_msg "Launching MongoDB on $CATALOG_DB_PORT"

    local extraopts=""
    [ "${DB_LISTEN_ALL}" = "true" ] && extraopts="--bind_ip_all"

    # Start MongoDB in its own session so terminal signals (e.g. Ctrl-C/SIGINT
    # sent to the whole foreground process group) do not reach mongod directly.
    # It must stay alive while the apps dump their DBs on shutdown.
    local mongod_pidfile="${CATALOG_DB_LOG_DIR}/mongod.pid"
    rm -f "${mongod_pidfile}"
    setsid sh -c 'echo $$ > "$1"; shift; exec mongod "$@"' sh "${mongod_pidfile}" \
        --port "${CATALOG_DB_PORT}" \
        --dbpath "${CATALOG_DB_DIR}" \
        ${extraopts} \
        >>"${CATALOG_DB_LOG_DIR}/mongo-$(now_s_str).log" 2>&1 &

    # Wait for the pidfile to be written, then save the real mongod PID
    local pid_wait=0
    while [ ! -s "${mongod_pidfile}" ] && [ "${pid_wait}" -lt 20 ]; do
        sleep 0.1
        pid_wait=$((pid_wait + 1))
    done
    [ -s "${mongod_pidfile}" ] || error "Could not read MongoDB pidfile: ${mongod_pidfile}"
    MONGO_PID=$(cat "${mongod_pidfile}")
    PIDS="${PIDS:-} ${MONGO_PID}"
    log_msg "MongoDB started with PID ${MONGO_PID} (isolated session)"

    # Wait for MongoDB to be ready
    if ! db_wait; then
        log_msg "MongoDB failed to start within ${DB_WAIT_MAX:-60}s. Check log: ${CATALOG_DB_LOG_DIR}/mongo-*.log"
        error "MongoDB did not start"
    fi

    # ---- Determine which dump to restore ----
    local restore_file=""

    # Priority 1: user-provided restore file
    local restore_custom="${CATALOG_DB_DUMP_DIR}/restore_${DB_PREFIX}.mongo"
    if [ -r "${restore_custom}" ]; then
        restore_file="${restore_custom}"
        log_msg "Using custom restore file: ${restore_file}"
    # Priority 2: Mongo9 target dump (or CATALOG_DB_DUMP_PATH)
    elif [ -r "${CATALOG_DB_DUMP_PATH}" ]; then
        restore_file="${CATALOG_DB_DUMP_PATH}"
        log_msg "Using Mongo9 dump: '${restore_file}'"
    # Priority 3: legacy Mongo4 dump (DB_DUMP_PATH), if different and readable
    elif [ -n "${CATALOG_DB_LEGACY_DUMP_PATH:-}" ] && [ "${CATALOG_DB_LEGACY_DUMP_PATH}" != "${CATALOG_DB_DUMP_PATH}" ] && [ -r "${CATALOG_DB_LEGACY_DUMP_PATH}" ]; then
        restore_file="${CATALOG_DB_LEGACY_DUMP_PATH}"
        log_msg "Using legacy Mongo4 dump (will be dumped to Mongo9 target on shutdown): '${restore_file}'"
    else
        log_msg "No restore needed"
    fi

    if [ -n "${restore_file}" ]; then
        db_restore "${restore_file}"
    fi
}
