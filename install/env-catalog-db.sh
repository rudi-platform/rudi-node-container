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
CATALOG_DB_DUMP_DIR=${CATALOG_DB_DUMP_DIR:-${MEDIA_DIR}/zone_db}
# DB_DUMP_PATH is the legacy name, still accepted as a fallback
CATALOG_DB_DUMP_PATH=${CATALOG_DB_DUMP_PATH:-${DB_DUMP_PATH:-${CATALOG_DB_DUMP_DIR}/db_${DB_PREFIX:-default}.mongo}}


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

    # Add automatic backup in logrotate
    cat >"${LOG_ROTATE_CONF}.d/rudi-db.conf"  <<EOF
${CATALOG_DB_DUMP_PATH} {
    missingok
    nocompress
    firstaction
        echo "[$(date -Is)] Catalog DB dump starting: '${CATALOG_DB_DUMP_PATH}'" >&2
        /usr/bin/mongodump --forceTableScan --gzip --archive='${CATALOG_DB_DUMP_PATH}' ${RUDI_CATALOG_DB_URI}
        echo "[$(date -Is)] Catalog DB dump finished (rc=$?)" >&2
    endscript
    postrotate
        rm -f '${CATALOG_DB_RESTORE_MARKER}'
	    cp -p '${CATALOG_DB_DUMP_PATH}'.1 '${CATALOG_DB_DUMP_PATH}'
    endscript
}
EOF
}

db_run() {
    # Starting MongoDB in the background
    log_msg "Launching MongoDB on $CATALOG_DB_PORT"

    local extraopts=""
    [ "${DB_LISTEN_ALL}" = "true" ] && extraopts="--bind_ip_all"

    # Start MongoDB in background, redirect stdout+stderr to log
    mongod \
        --port ${CATALOG_DB_PORT} \
        --dbpath "${CATALOG_DB_DIR}" \
        ${extraopts} \
        >>"${CATALOG_DB_LOG_DIR}/mongo-$(now_s_str).log" 2>&1 &

    # Save PID for later stop
    PIDS="${PIDS:-} $!"
    log_msg "MongoDB started with PID $!"

    # Wait for MongoDB to be ready
    if ! db_wait; then
        log_msg "MongoDB failed to start within ${DB_WAIT_MAX:-60}s. Check log: ${CATALOG_DB_LOG_DIR}/mongo-*.log"
        error "MongoDB did not start"
    fi

    # ---- Determine which dump to restore ----

    # Priority 1: user-provided restore file
    local restore_file="${CATALOG_DB_DUMP_DIR}/restore_${DB_PREFIX}.mongo"
    if [ -r "${restore_file}" ]; then
        log_msg "Using custom restore file: ${restore_file}"
    # Priority 2: default dump archive
    elif [ ! -f "${CATALOG_DB_RESTORE_MARKER}" ] && [ -r "${CATALOG_DB_DUMP_PATH}" ]; then
        restore_file="${CATALOG_DB_DUMP_PATH}"
        log_msg "Using default dump: '${restore_file}'"
    else
        restore_file=""
        log_msg "No restore needed"
    fi
    # ---- Perform restore if needed ----
    if [ -n "${restore_file}" ]; then
        db_restore "${restore_file}"
    fi
}
