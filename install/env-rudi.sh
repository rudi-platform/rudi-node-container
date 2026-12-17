#
# Global configuration
set -o nounset

# Helper: append :PORT only when PORT is non-empty
url_with_optional_port() {
  local base="$1"
  local port="${2:-}"
  if [ -n "${port}" ]; then
    printf '%s:%s' "${base}" "${port}"
  else
    printf '%s' "${base}"
  fi
}

#
# Global RUDI Config
NODE_PUBLIC_URL="${NODE_PUBLIC_URL:-http://localhost}"

PORTAL_URL=${PORTAL_URL:-0}
PORTAL_USER=${PORTAL_USER:-0}
PORTAL_PASS=${PORTAL_PASS:-0}
PORTAL_REQ_TIMEOUT=${PORTAL_REQ_TIMEOUT:-5000}
PORTAL_MAX_RETRIES=${PORTAL_MAX_RETRIES:-3}
PORTAL_INITIAL_DELAY=${PORTAL_INITIAL_DELAY:-500}

DB_PREFIX=${DB_PREFIX:-}
NODE_BASE_PORT=${NODE_BASE_PORT:-3030}
CATALOG_DB_PORT=${CATALOG_DB_PORT:-27017}

MONGODB_URI=${MONGODB_URI:-"${MONGODB:-mongodb://127.0.0.1:${CATALOG_DB_PORT}}"}

# Data/layout migration (container): RUDI_MIGRATION_AUTO true/false; if unset fallback to CATALOG_MIGRATION_ACTIVE
# TODO: change this for no-migration containers
RUDI_MIGRATION_AUTO=${RUDI_MIGRATION_AUTO:-true} # 2.9.0mig only
# Activate migration (catalog schema and fallback for data layout if RUDI_MIGRATION_AUTO unset): true | false
CATALOG_MIGRATION_ACTIVE=${CATALOG_MIGRATION_ACTIVE:-true}
# !! TODO remove this line and uncomment the line above
CONTACT_SUPPORT=${CONTACT_SUPPORT:-community@rudi-univ-rennes1.fr}

#
# Domains
LOCAL_INTERFACE=0.0.0.0
LOCAL_URL=${LOCAL_URL:-http://localhost}
TRUSTED_DOMAINS=${TRUSTED_DOMAINS:-}
# Sets different flags such as debug level or cookie security. Set to production | staging | development
ENV=${ENV:-production}

#
# Port Allocation
CATALOG_PORT=${CATALOG_PORT:-$((${NODE_BASE_PORT} + 0))}
STORAGE_PORT=${STORAGE_PORT:-$((${NODE_BASE_PORT} + 1))}
MANAGER_PORT=${MANAGER_PORT:-$((${NODE_BASE_PORT} + 2))}

# Module URLs
CATALOG_LOCAL_URL="${CATALOG_LOCAL_URL:-$(url_with_optional_port "${LOCAL_URL}" "${CATALOG_PORT}")}"
STORAGE_LOCAL_URL="${STORAGE_LOCAL_URL:-$(url_with_optional_port "${LOCAL_URL}" "${STORAGE_PORT}")}"
MANAGER_LOCAL_URL="${MANAGER_LOCAL_URL:-$(url_with_optional_port "${LOCAL_URL}" "${MANAGER_PORT}")}"

[ -z ${CATALOG_PREFIX+x} ] && CATALOG_PREFIX="catalog"
[ -z ${STORAGE_PREFIX+x} ] && STORAGE_PREFIX="storage"
[ -z ${MANAGER_PREFIX+x} ] && MANAGER_PREFIX="manager"

CATALOG_PUBLIC_URL="${CATALOG_PUBLIC_URL:-$(url_with_optional_port "${NODE_PUBLIC_URL}" "${CATALOG_PORT}")}"
STORAGE_PUBLIC_URL="${STORAGE_PUBLIC_URL:-$(url_with_optional_port "${NODE_PUBLIC_URL}" "${STORAGE_PORT}")}"
MANAGER_PUBLIC_URL="${MANAGER_PUBLIC_URL:-$(url_with_optional_port "${NODE_PUBLIC_URL}" "${MANAGER_PORT}")}"

#
# Main Directories
APP_DIR="${APP_DIR:-/app/rudi-node}"
INI_DIR="${INI_DIR:-/app/config/ini}"
SAFE_DIR="${SAFE_DIR:-/app/config/safe}"
MEDIA_DIR="${MEDIA_DIR:-/data/media}"
LOG_DIR="${LOG_DIR:-/data/log}"
DB_DIR="${DB_DIR:-/data/db}"
PUBKEY_DIR="${PUBKEY_DIR:-/data/keys}"
BACKUP_DIR="${BACKUP_DIR:-/data/backups}"

#
# Extra
DB_WAIT_MAX=${DB_WAIT_MAX:-60}
LOG_ROTATE_CONF=${LOG_ROTATE_CONF:-${INI_DIR}/log_rotate}
GLOBAL_VARS="APP_DIR INI_DIR SAFE_DIR MEDIA_DIR LOG_DIR BACKUP_DIR MONGODB_URI DB_PREFIX PUBKEY_DIR "
GLOBAL_VARS="${GLOBAL_VARS} PORTAL_URL PORTAL_USER PORTAL_PASS PORTAL_REQ_TIMEOUT PORTAL_MAX_RETRIES PORTAL_INITIAL_DELAY"
GLOBAL_VARS="${GLOBAL_VARS} LOCAL_INTERFACE LOCAL_URL TRUSTED_DOMAINS"
GLOBAL_VARS="${GLOBAL_VARS} CATALOG_PORT CATALOG_LOCAL_URL CATALOG_PREFIX CATALOG_PUBLIC_URL CATALOG_MIGRATION_ACTIVE RUDI_MIGRATION_AUTO CONTACT_SUPPORT"
GLOBAL_VARS="${GLOBAL_VARS} STORAGE_PORT STORAGE_LOCAL_URL STORAGE_PREFIX STORAGE_PUBLIC_URL"
GLOBAL_VARS="${GLOBAL_VARS} MANAGER_PORT MANAGER_LOCAL_URL MANAGER_PREFIX MANAGER_PUBKEY_DIR"

assert_key() {
    local keyname=${1:-myprivate}
    local user=${2:-rudiadm}
    local group=${3:-rudi}
    local kfile=${SAFE_DIR}/${keyname}
    test -d ${SAFE_DIR} || mkdir -p ${SAFE_DIR}
    test -d ${SAFE_DIR} || error "Could not find ${SAFE_DIR}"
    test -e ${kfile} || ssh-keygen -t ecdsa -b 384 -C "$keyname" -q -N '' -f "${kfile}" || error "Could not generate key $keyname"
    chown $user:$group ${kfile}
    chmod 400 ${kfile}
    chmod 440 ${kfile}.pub
    # -f: the destination is chmod 440, so cp must unlink it before rewriting
    cp -p -f ${kfile}.pub ${PUBKEY_DIR}/
}

dirCheck() {
    local dir=${1}
    test -d ${dir} -o -r ${dir} || mkdir -p ${dir}
    test -d ${dir} -a -w ${dir}
}

rudi_check() {
    local user=${1:-rudiadm}
    local group=${2:-rudi}
    test -d ${APP_DIR} || error "Could not find ${APP_DIR}"
    dirCheck ${INI_DIR} || error "Could not access or create ${INI_DIR}"
    dirCheck ${SAFE_DIR} || error "Could not access or create ${SAFE_DIR}"
    dirCheck ${LOG_DIR} || error "Could not access or create ${LOG_DIR}"
    dirCheck ${MEDIA_DIR} || error "Could not access or create ${MEDIA_DIR}"
    dirCheck ${DB_DIR} || error "Could not access or create ${DB_DIR}"
    dirCheck ${PUBKEY_DIR} || error "Could not access or create ${PUBKEY_DIR}"
    dirCheck ${BACKUP_DIR} || error "Could not access or create ${BACKUP_DIR}"

    chown $user:$group ${INI_DIR} ${SAFE_DIR} ${LOG_DIR} ${DB_DIR} ${BACKUP_DIR}
    chmod 770 ${INI_DIR} ${SAFE_DIR} ${LOG_DIR} ${DB_DIR} ${BACKUP_DIR}

    mkdir -p ${LOG_ROTATE_CONF}.d || error "Could not create ${LOG_ROTATE_CONF}.d"

    local log_rotate_default=${INI_DIR}/log_rotate_default.conf
    [ -r ${log_rotate_default} ] && cat ${log_rotate_default} >${LOG_ROTATE_CONF}.conf
    printf "# Include config files\ninclude ${LOG_ROTATE_CONF}.d\n" >>${LOG_ROTATE_CONF}.conf || error "Could not initialize logrotate"
}

RUDI_LOGROTATE_WATCH_PID=""

rudi_run() {
    (
        sleep 60
        watch -t -n 60 \
            "/usr/sbin/logrotate --state ${SAFE_DIR}/logrotate.state ${LOG_ROTATE_CONF}.conf" \
            >>${LOG_DIR}/crontab.log || error "Could not launch cron"
    ) &
    RUDI_LOGROTATE_WATCH_PID="$!"
}

rudi_force_backup() {
    # Manual/debug only. Do not rely on this at container shutdown for DB dumps.
    /usr/sbin/logrotate -f --state ${SAFE_DIR}/logrotate.state ${LOG_ROTATE_CONF}.conf
}

_preprocess_keys() {
    for k in ${GLOBAL_VARS}; do
        echo -n " -e" 's~@'${k}'@~'$(eval echo -n \$${k})'~g'
    done
}

preprocess() {
    local file=${1:-conf.ini}
    [ -r ${file}.am ] || return
    sed $(_preprocess_keys) \
        <${file}.am \
        >${file} || error "Could not preprocess: ${file}"
}
