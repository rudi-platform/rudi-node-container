#
# From global configuration
ROOT_DIR=$(dirname $(readlink -f $0))
source ${ROOT_DIR}/env-rudi.sh
test -r ./rudinode-version && source ./rudinode-version
VERSION="${VERSION:-"unset"}"
TAG=${TAG:-RUDI-node-$VERSION}

#
# URL
MANAGER_APP_DIR=${MANAGER_APP_DIR:-${APP_DIR}/rudi-manager}
MANAGER_PUBKEY_DIR=${MANAGER_PUBKEY_DIR:-""}

#
# Config files
MANAGER_CONF="${MANAGER_CONF:-${INI_DIR}/rudi-manager-conf.ini}"

# Tag for the container, usually the RUDI node version

#
# DB configuration
DB_PREFIX=${DB_PREFIX:-default_}
if [ -z "${MANAGER_DB_EXPLICIT+x}" ]; then
    if [ -n "${MANAGER_DB_DIR+x}" ] || [ -n "${MANAGER_DB_PATH+x}" ]; then
        MANAGER_DB_EXPLICIT=true
    else
        MANAGER_DB_EXPLICIT=false
    fi
fi
MANAGER_DB_DIR=${MANAGER_DB_DIR:-${DB_DIR}/sqlite}
MANAGER_DB_PATH=${MANAGER_DB_PATH:-${MANAGER_DB_DIR}/rudi_manager.db}
MANAGER_DUMP_DIR=${MANAGER_DUMP_DIR:-${MEDIA_DIR}/zone_db}
MANAGER_DUMP_PATH=${MANAGER_DUMP_PATH:-${MANAGER_DUMP_DIR}/manager_db_${DB_PREFIX}.sqlite}

log_msg Init RUDI Manager variables

manager_check() {
    test -z "${MANAGER_GIT_REV:-}" && error "manager git rev not set"
    test -d ${MANAGER_APP_DIR}  || error "Could not find ${MANAGER_APP_DIR}"

    preprocess ${MANAGER_CONF}
    test -r ${MANAGER_CONF}     || error "Could not find ${MANAGER_CONF}"

    mkdir -p "${MANAGER_DB_DIR}" || error "Could not create ${MANAGER_DB_DIR}"
    test -d "${MANAGER_DB_DIR}" -a -w "${MANAGER_DB_DIR}" || error "Could not access/write ${MANAGER_DB_DIR}"
    # Ensure writable by container user when running as rudiadm
    chown rudiadm:rudi "${MANAGER_DB_DIR}" 2>/dev/null || true
    chmod 770 "${MANAGER_DB_DIR}" 2>/dev/null || true

    assert_key store_mngr rudiadm rudi
    assert_key catalog_mngr rudiadm rudi

    cat >${LOG_ROTATE_CONF}.d/rudi-manager.conf  <<EOF
${MANAGER_DUMP_PATH} {
    missingok
    notifempty
}
EOF

    [ ! -r ${MANAGER_DB_PATH} -a -e ${MANAGER_DUMP_PATH} ] &&
        /usr/bin/install -m 640 -o rudiadm -g rudi ${MANAGER_DUMP_PATH} ${MANAGER_DB_PATH}
}

manager_run() {
    local env=${ENV:-"production"}
    local su_flag=""

    # Let's check if $SU is set
    #   https://stackoverflow.com/a/13864829/1563072
    [ -z ${SU+x} ] || su_flag="--su ${SU}"

    # Starting RUDI node Manager backend (node_env!="development" => serves the built front-end)
    log_msg "Launching RUDI node module: Manager"
    cd "${MANAGER_APP_DIR}" || error "Manager application directory not found"

    touch ${MANAGER_DUMP_PATH}
    exec setsid node run-rudinode-manager.js                \
        ${su_flag}                              \
        --tag "$TAG"                            \
        --node_env "$env"                       \
        --db_dump_path "$MANAGER_DB_DUMP_PATH"  \
        --hash "$MANAGER_GIT_REV"               \
        --url "$MANAGER_PUBLIC_URL"             \
        --conf "$MANAGER_CONF"                  \
        --db "$MANAGER_DB_PATH"                 ||
            error "Could not launch app in ${MANAGER_APP_DIR}"
}
