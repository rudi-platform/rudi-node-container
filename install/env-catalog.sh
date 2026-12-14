#
# From global configuration
ROOT_DIR=$(dirname $(readlink -f $0))
source ${ROOT_DIR}/env-rudi.sh

#
# URL
CATALOG_APP_DIR=${CATALOG_APP_DIR:-${APP_DIR}/rudi-catalog}

#
# Config files
CATALOG_CONF="${CATALOG_CONF:-${INI_DIR}/rudi-catalog-conf.ini}"
PORTAL_CONF="${PORTAL_CONF:-${INI_DIR}/rudi-catalog-portal.ini}"

CATALOG_EXTERNAL_PROFILES="${CATALOG_EXTERNAL_PROFILES:-${INI_DIR}/rudi-catalog-profiles.ini}"
CATALOG_PROFILES="${CATALOG_PROFILES:-${SAFE_DIR}/rudi-catalog-profiles.ini}"

#
# DB configuration
CATALOG_DB_NAME=${CATALOG_DB_NAME:-${DB_PREFIX}rudi_catalog}
CATALOG_DB_URI="${CATALOG_DB_URI:-${RUDI_CATALOG_DB_URI}/${CATALOG_DB_NAME}}"
# CATALOG_DB_DUMP_PATH is set by env-catalog-db.sh (env/legacy/mongo9 rules); do not override with a directory fallback here.
# echo "D CATALOG_DB_URI=$CATALOG_DB_URI"

log_msg Init RUDI Catalog variables

generateProfile() {
    local name=${1:-invited}
    local key=${2:-${PUBKEY_DIR}/invited.pub}
    cat <<EOF
;--------------------------------------------------------------------------
; Profile for ${name}
;--------------------------------------------------------------------------
[rudi_node_${name}]
pub_key=${key}
routes[]="all"
EOF

}

catalog_check() {
    test -z "${CATALOG_GIT_REV:-}" && error "catalog git rev not set"
    test -d ${CATALOG_APP_DIR} || error "Could not find ${CATALOG_APP_DIR}"

    preprocess ${CATALOG_CONF}
    preprocess ${CATALOG_EXTERNAL_PROFILES}
    preprocess ${PORTAL_CONF}

    generateProfile manager ${PUBKEY_DIR}/catalog_mngr.pub >${CATALOG_PROFILES}
    cat ${CATALOG_EXTERNAL_PROFILES} >>${CATALOG_PROFILES}

    test -r ${CATALOG_CONF}     || error "Could not find ${CATALOG_CONF}"
    test -r ${CATALOG_PROFILES} || error "Could not find ${CATALOG_PROFILES}"
    test -r ${PORTAL_CONF}      || error "Could not find ${PORTAL_CONF}"
}

catalog_run() {
    local env=${ENV:-"production"}

    # Starting RUDI node Catalog
    log_msg "Launching RUDI node module: Catalog"
    # echo "D Node version=$(node --version)"
    cd "${CATALOG_APP_DIR}" || error "Catalog application directory not found"
    # echo "$CATALOG_PROFILES"
    ls -lah "$CATALOG_PROFILES"

    exec setsid node run-rudinode-catalog.js                \
        --db_dump_path "$CATALOG_DB_DUMP_PATH"  \
        --node_env "$env"                       \
        --app_env "$env"                        \
        --hash "$CATALOG_GIT_REV"               \
        --url "$CATALOG_PUBLIC_URL"             \
        --conf "$CATALOG_CONF"                  \
        --db_uri "$CATALOG_DB_URI"              \
        --profiles "$CATALOG_PROFILES"          \
        --portal_conf "$PORTAL_CONF"            ||
            error "Could not launch app in ${CATALOG_APP_DIR}"
}
