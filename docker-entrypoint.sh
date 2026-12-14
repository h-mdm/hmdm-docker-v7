#!/bin/sh
set -eu

# Escapes characters that are special in the right-hand side of a sed s|||
# substitution when | is the delimiter: |, & and backslash.
escape_sed_replace() {
    printf '%s' "$1" | sed 's|[|\&\\]|\\&|g'
}

# Escapes XML special characters for use in attribute values.
escape_xml() {
    printf '%s' "$1" | sed \
        -e 's|&|\&amp;|g' \
        -e 's|<|\&lt;|g' \
        -e 's|>|\&gt;|g' \
        -e 's|"|\&quot;|g'
}

# Escapes a value for safe substitution into XML content via sed (| delimiter).
escape_xml_sed() {
    escape_sed_replace "$(escape_xml "$1")"
}

# The entrypoint runs in two modes: as root (Docker Compose, where bind mounts
# and migrated V5 data need chown) and as the tomcat user (Kubernetes, where
# ownership is fixed by image layers + fsGroup). IS_ROOT selects the branch.
IS_ROOT=0
if [ "$(id -u)" -eq 0 ]; then
    IS_ROOT=1
fi

# Owner changes make sense only for root. Under non-root the owner is already
# correct (image layers built for tomcat 999, volumes covered by fsGroup).
own() {
    if [ "${IS_ROOT}" -eq 1 ]; then
        chown "$@"
    fi
}

: "${HMDM_URL:?HMDM_URL must be set}"
: "${BASE_DOMAIN:?BASE_DOMAIN must be set}"
: "${SHARED_SECRET:?SHARED_SECRET must be set}"

if [ "${SQL_PASS:-}" = "Ch@nGeMe" ]; then
    echo "WARNING: SQL_PASS is still the default value 'Ch@nGeMe'. Change it before production use." >&2
fi

TOMCAT_DIR=${CATALINA_HOME}
BASE_DIR=${TOMCAT_DIR}/work
CACHE_DIR=${BASE_DIR}/cache
WEBAPPS_DIR=${TOMCAT_DIR}/webapps
CONFIG_DIR=${TOMCAT_DIR}/conf/Catalina/localhost
FORCE_RECONFIGURE=${FORCE_RECONFIGURE:-}
INSTALL_LANGUAGE=${INSTALL_LANGUAGE:-en}
# Kubernetes mode: expects split PVC mounts (work/files, work/plugins) and
# skips the /etc/hosts update. Empty (default) = Docker Compose behaviour.
K8S_MODE=${K8S_MODE:-}
WAR_NAME=$(basename "${HMDM_URL%%\?*}")
CACHED_WAR=${CACHE_DIR}/${WAR_NAME}
INSTALLED_WAR=${WEBAPPS_DIR}/ROOT.war
INSTALLED_ROOT=${WEBAPPS_DIR}/ROOT

# Bounded startup waits; the container fails instead of waiting forever when
# PostgreSQL or the HTTPS certificate never becomes available (k8s audit 4.3).
STARTUP_TIMEOUT_DB=${STARTUP_TIMEOUT_DB:-300}
STARTUP_TIMEOUT_CERT=${STARTUP_TIMEOUT_CERT:-120}

# Keystore password used to protect the Tomcat PKCS12 keystore and to configure
# server.xml. A random password is generated per start when it is not supplied.
KEYSTORE_PASSWORD=${KEYSTORE_PASSWORD:-$(openssl rand -base64 18)}
# Export so the password reaches openssl/keytool via env: rather than on the
# command line (where it would be visible in /proc/*/cmdline).
export KEYSTORE_PASSWORD

# Scheme of the public URL given to devices (base.url and initial APK URLs).
# PROTOCOL only controls TLS inside the container. Empty = same as PROTOCOL.
# Set to https when TLS is terminated outside the container (e.g. an Ingress).
PUBLIC_PROTOCOL=${PUBLIC_PROTOCOL:-${PROTOCOL}}
case "${PUBLIC_PROTOCOL}" in
    http|https) ;;
    *)
        echo "FATAL: PUBLIC_PROTOCOL must be http or https, got '${PUBLIC_PROTOCOL}'" >&2
        exit 1
        ;;
esac

# Termination flag set by the SIGTERM/SIGINT trap during startup.
EXIT_FLAG=0
trap 'EXIT_FLAG=1' TERM INT

if [ "${INSTALL_LANGUAGE}" != ru ]; then
    INSTALL_LANGUAGE=en
fi

mkdir -p "${CACHE_DIR}" "${BASE_DIR}/files" "${BASE_DIR}/plugins" "${BASE_DIR}/logs" "${CONFIG_DIR}" "${TOMCAT_DIR}/ssl"

if [ "${K8S_MODE}" = true ]; then
    # Kubernetes mode expects separate PVC mounts on work/files and work/plugins
    # (and work/emails when email templates are customized), with cache/logs on
    # emptyDir. Fail fast on a missing or read-only data directory and warn about
    # layout mismatches so data loss is not silent.
    if [ "${IS_ROOT}" -eq 1 ]; then
        echo "WARNING: running as root in Kubernetes mode; set runAsUser/runAsGroup: 999 in the Pod securityContext." >&2
    fi
    if grep -qs "[[:space:]]${BASE_DIR}[[:space:]]" /proc/mounts; then
        echo "WARNING: ${BASE_DIR} is a broad mount; in Kubernetes mode prefer separate PVCs on work/files and work/plugins." >&2
    fi
    for data_dir in "${BASE_DIR}/files" "${BASE_DIR}/plugins"; do
        if [ ! -d "${data_dir}" ] || [ ! -w "${data_dir}" ]; then
            echo "FATAL: ${data_dir} is missing or not writable by uid $(id -u) gid $(id -g)." >&2
            echo "Hint: set runAsUser/fsGroup to 999 and create the data directories with an" >&2
            echo "initContainer running as uid 999 (see kubernetes/README.md); subPath" >&2
            echo "directories created by kubelet are root-owned and not covered by fsGroup." >&2
            exit 1
        fi
        if ! grep -qs "[[:space:]]${data_dir}[[:space:]]" /proc/mounts; then
            echo "WARNING: ${data_dir} is not a mount point; the PVC may not be attached and data will not persist." >&2
        fi
    done
    if ! grep -qs "[[:space:]]${BASE_DIR}/emails[[:space:]]" /proc/mounts; then
        echo "WARNING: ${BASE_DIR}/emails is not a mount point; customized email templates will not persist." >&2
    fi
fi

if [ "${K8S_MODE}" = true ] && [ -n "${LOCAL_IP:-}" ]; then
    echo "WARNING: LOCAL_IP is ignored in Kubernetes mode; use hostAliases in the Pod spec." >&2
elif [ -n "${LOCAL_IP:-}" ]; then
    if [ -w /etc/hosts ]; then
        if ! grep -q "[[:space:]]${BASE_DOMAIN}\([[:space:]]\|$\)" /etc/hosts || [ "${FORCE_RECONFIGURE}" = true ]; then
            HOSTS_TMP=/etc/hosts.tmp
            grep -v "[[:space:]]${BASE_DOMAIN}\([[:space:]]\|$\)" /etc/hosts > "${HOSTS_TMP}" || true
            printf '%s %s\n' "${LOCAL_IP}" "${BASE_DOMAIN}" >> "${HOSTS_TMP}"
            mv "${HOSTS_TMP}" /etc/hosts
        fi
    else
        # /etc/hosts may be read-only (e.g. Kubernetes read-only root or a
        # rootless run); do not fail startup, and point at the alternatives.
        echo "WARNING: LOCAL_IP is set but /etc/hosts is not writable." >&2
        echo "Use hostAliases in the Kubernetes Pod spec or --add-host in Docker instead." >&2
    fi
fi

if [ "${FORCE_RECONFIGURE}" = true ] && [ -f "${CACHED_WAR}" ]; then
    rm -f "${CACHED_WAR}"
fi

WEB_UPDATE_APPLIED=
UPDATE_MANIFEST=${BASE_DIR}/files/hmdm_web_update_manifest.txt
if [ -f "${UPDATE_MANIFEST}" ]; then
    UPDATE_WAR=$(cat "${UPDATE_MANIFEST}")
    if [ ! -f "${UPDATE_WAR}" ]; then
        echo "${UPDATE_WAR} is not found." >&2
        exit 1
    fi
    rm -rf "${INSTALLED_ROOT}"
    install -m 0644 "${UPDATE_WAR}" "${INSTALLED_WAR}"
    rm -f "${UPDATE_WAR}" "${UPDATE_MANIFEST}"
    WEB_UPDATE_APPLIED=true
fi

if [ ! -f "${CACHED_WAR}" ]; then
    WAR_TMP=${CACHED_WAR}.tmp
    rm -f "${WAR_TMP}"
    if [ -n "${DOWNLOAD_CREDENTIALS}" ]; then
        # DOWNLOAD_CREDENTIALS retains the V5 command-line format for compatibility.
        # shellcheck disable=SC2086
        wget ${DOWNLOAD_CREDENTIALS} "${HMDM_URL}" -O "${WAR_TMP}"
    else
        wget "${HMDM_URL}" -O "${WAR_TMP}"
    fi
    if [ "${EXIT_FLAG}" -eq 1 ]; then
        echo "Termination signal received during WAR download, shutting down." >&2
        rm -f "${WAR_TMP}"
        exit 0
    fi
    if [ -n "${HMDM_URL_SHA256:-}" ]; then
        WAR_SHA256=$(printf '%s' "${HMDM_URL_SHA256}" | tr 'A-F' 'a-f')
        case "${WAR_SHA256}" in
            *[!0-9a-f]*)
                echo "FATAL: HMDM_URL_SHA256 must be 64 hexadecimal characters" >&2
                rm -f "${WAR_TMP}"
                exit 12
                ;;
        esac
        if [ "${#WAR_SHA256}" -ne 64 ]; then
            echo "FATAL: HMDM_URL_SHA256 must be 64 hexadecimal characters" >&2
            rm -f "${WAR_TMP}"
            exit 12
        fi
        if ! printf '%s  %s\n' "${WAR_SHA256}" "${WAR_TMP}" | sha256sum -c - >/dev/null 2>&1; then
            echo "FATAL: SHA-256 of the downloaded WAR does not match HMDM_URL_SHA256" >&2
            rm -f "${WAR_TMP}"
            exit 12
        fi
    fi
    mv "${WAR_TMP}" "${CACHED_WAR}"
fi

if [ -z "${WEB_UPDATE_APPLIED}" ] && { [ ! -f "${INSTALLED_WAR}" ] || [ "${FORCE_RECONFIGURE}" = true ]; }; then
    rm -rf "${INSTALLED_ROOT}"
    install -m 0644 "${CACHED_WAR}" "${INSTALLED_WAR}"
fi

if [ ! -f "${BASE_DIR}/log4j-hmdm.xml" ] || [ "${FORCE_RECONFIGURE}" = true ]; then
    sed "s|_LOG_LEVEL_|$(escape_xml_sed "${LOG_LEVEL:-INFO}")|g" \
        /opt/hmdm/templates/conf/log4j_template.xml > "${BASE_DIR}/log4j-hmdm.xml.tmp"
    install -m 0644 "${BASE_DIR}/log4j-hmdm.xml.tmp" "${BASE_DIR}/log4j-hmdm.xml"
    rm -f "${BASE_DIR}/log4j-hmdm.xml.tmp"
fi

if [ ! -f "${BASE_DIR}/emails/en/recovery_body.txt" ] || [ "${FORCE_RECONFIGURE}" = true ]; then
    # The emails directory may be a separate mount point (subPath in Kubernetes);
    # never `rm -rf` the mount point itself (EBUSY). Reset only its contents, or
    # copy without overwriting existing files on a first start.
    mkdir -p "${BASE_DIR}/emails"
    if [ "${FORCE_RECONFIGURE}" = true ]; then
        find "${BASE_DIR}/emails" -mindepth 1 -delete
        cp -R /opt/hmdm/templates/emails/. "${BASE_DIR}/emails/"
    else
        cp -Rn /opt/hmdm/templates/emails/. "${BASE_DIR}/emails/"
    fi
    own -R tomcat:tomcat "${BASE_DIR}/emails"
fi

if [ ! -f "${CONFIG_DIR}/ROOT.xml" ] || [ "${FORCE_RECONFIGURE}" = true ]; then
    sed \
        -e "s|_SQL_HOST_|$(escape_xml_sed "${SQL_HOST}")|g" \
        -e "s|_SQL_PORT_|$(escape_xml_sed "${SQL_PORT}")|g" \
        -e "s|_SQL_BASE_|$(escape_xml_sed "${SQL_BASE}")|g" \
        -e "s|_SQL_USER_|$(escape_xml_sed "${SQL_USER}")|g" \
        -e "s|_SQL_PASS_|$(escape_xml_sed "${SQL_PASS}")|g" \
        -e "s|_PROTOCOL_|$(escape_xml_sed "${PUBLIC_PROTOCOL}")|g" \
        -e "s|_BASE_DOMAIN_|$(escape_xml_sed "${BASE_DOMAIN}")|g" \
        -e "s|_SHARED_SECRET_|$(escape_xml_sed "${SHARED_SECRET}")|g" \
        -e "s|_APK_TRUSTED_URL_|$(escape_xml_sed "${APK_TRUSTED_URL:-${PUBLIC_PROTOCOL}://${BASE_DOMAIN}}")|g" \
        -e "s|_LANGUAGE_|$(escape_xml_sed "${INSTALL_LANGUAGE}")|g" \
        -e "s|_SECURE_ENROLLMENT_|$(escape_xml_sed "${SECURE_ENROLLMENT:-0}")|g" \
        -e "s|_MQTT_PORT_|$(escape_xml_sed "${MQTT_PORT:-31000}")|g" \
        -e "s|_PROXY_ADDRESSES_|$(escape_xml_sed "${PROXY_ADDRESSES:-}")|g" \
        -e "s|_PROXY_IP_HEADER_|$(escape_xml_sed "${PROXY_IP_HEADER:-X-Forwarded-For}")|g" \
        -e "s|_SMTP_HOST_|$(escape_xml_sed "${SMTP_HOST:-}")|g" \
        -e "s|_SMTP_PORT_|$(escape_xml_sed "${SMTP_PORT:-587}")|g" \
        -e "s|_SMTP_SSL_|$(escape_xml_sed "${SMTP_SSL:-0}")|g" \
        -e "s|_SMTP_STARTTLS_|$(escape_xml_sed "${SMTP_STARTTLS:-1}")|g" \
        -e "s|_SMTP_USERNAME_|$(escape_xml_sed "${SMTP_USERNAME:-}")|g" \
        -e "s|_SMTP_PASSWORD_|$(escape_xml_sed "${SMTP_PASSWORD:-}")|g" \
        -e "s|_SMTP_FROM_|$(escape_xml_sed "${SMTP_FROM:-}")|g" \
        /opt/hmdm/templates/conf/context_template.xml > "${CONFIG_DIR}/ROOT.xml"

    # SMTP is disabled unless SMTP_HOST is set: comment the SMTP block out to
    # preserve the previous behaviour of the template.
    if [ -z "${SMTP_HOST:-}" ]; then
        sed -i -E 's#^([[:space:]]*)(<Parameter name="smtp\.(host|port|ssl|starttls|username|password|from)"[^>]*/>)#\1<!-- \2 -->#' \
            "${CONFIG_DIR}/ROOT.xml"
    fi

    # Reverse-proxy parameters are active only when trusted proxy addresses
    # are configured; otherwise comment them out.
    if [ -z "${PROXY_ADDRESSES:-}" ]; then
        sed -i -E 's#^([[:space:]]*)(<Parameter name="proxy\.(addresses|ip\.header)"[^>]*/>)#\1<!-- \2 -->#' \
            "${CONFIG_DIR}/ROOT.xml"
    fi

    own tomcat:tomcat "${CONFIG_DIR}/ROOT.xml"
fi

if [ "${IS_ROOT}" -eq 1 ]; then
    for directory in "${BASE_DIR}" "${CONFIG_DIR}" "${WEBAPPS_DIR}" "${TOMCAT_DIR}/logs"; do
        chown -R tomcat:tomcat "${directory}"
    done
fi

# Generate server.xml. The HTTPS connector is spliced in only when
# PROTOCOL=https; in HTTP mode the marker is dropped so Tomcat does not
# initialize an HTTPS connector (and log SEVERE) without a keystore. The
# keystore is recreated on every HTTPS start, so server.xml is regenerated on
# every start to stay consistent with it.
HTTPS_CONNECTOR_FILE="${TOMCAT_DIR}/ssl/https_connector.xml"
if [ "${PROTOCOL}" = https ]; then
    sed "s|_KEYSTORE_PASSWORD_|$(escape_xml_sed "${KEYSTORE_PASSWORD}")|g" \
        /opt/hmdm/templates/https_connector_template.xml > "${HTTPS_CONNECTOR_FILE}"
else
    : > "${HTTPS_CONNECTOR_FILE}"
fi
awk -v frag="${HTTPS_CONNECTOR_FILE}" \
    '/<!--_HTTPS_CONNECTOR_-->/ { while ((getline line < frag) > 0) print line; next }
     { print }' \
    /opt/hmdm/templates/server_template.xml > "${TOMCAT_DIR}/conf/server.xml"
own tomcat:tomcat "${TOMCAT_DIR}/conf/server.xml"

if [ "${PROTOCOL}" = https ]; then
    if [ "${HTTPS_LETSENCRYPT:-true}" = true ]; then
        CERT_PATH=/etc/letsencrypt/live/${BASE_DOMAIN}
        echo "Looking for SSL keys in ${CERT_PATH}..."
        cert_wait=0
        until [ -f "${CERT_PATH}/${HTTPS_PRIVKEY}" ]; do
            if [ "${EXIT_FLAG}" -eq 1 ]; then
                echo "Termination signal received while waiting for certificates." >&2
                exit 0
            fi
            cert_wait=$((cert_wait + 5))
            if [ "${cert_wait}" -ge "${STARTUP_TIMEOUT_CERT}" ]; then
                echo "FATAL: certificate ${CERT_PATH}/${HTTPS_PRIVKEY} not found after ${STARTUP_TIMEOUT_CERT}s" >&2
                exit 10
            fi
            echo "Keys not found, waiting..."
            sleep 5
        done
    else
        CERT_PATH=${HTTPS_CERT_PATH}
    fi
    if [ ! -f "${CERT_PATH}/${HTTPS_PRIVKEY}" ] \
        || [ ! -f "${CERT_PATH}/${HTTPS_CERT}" ] \
        || [ ! -f "${CERT_PATH}/${HTTPS_FULLCHAIN}" ]; then
        echo "HTTPS certificate files are missing in ${CERT_PATH}" >&2
        exit 1
    fi
    CERT_PUBLIC_KEY=$(
        openssl x509 \
            -in "${CERT_PATH}/${HTTPS_CERT}" \
            -pubkey -noout |
        openssl pkey -pubin -outform DER |
        sha256sum
    )
    KEY_PUBLIC_KEY=$(
        openssl pkey \
            -in "${CERT_PATH}/${HTTPS_PRIVKEY}" \
            -pubout -outform DER |
        sha256sum
    )
    if [ "${CERT_PUBLIC_KEY}" != "${KEY_PUBLIC_KEY}" ]; then
        echo "HTTPS certificate and private key do not match" >&2
        exit 1
    fi
    openssl pkcs12 -export \
        -out "${TOMCAT_DIR}/ssl/hmdm.p12.tmp" \
        -inkey "${CERT_PATH}/${HTTPS_PRIVKEY}" \
        -in "${CERT_PATH}/${HTTPS_CERT}" \
        -certfile "${CERT_PATH}/${HTTPS_FULLCHAIN}" \
        -name tomcat \
        -passout "env:KEYSTORE_PASSWORD"
    mv "${TOMCAT_DIR}/ssl/hmdm.p12.tmp" "${TOMCAT_DIR}/ssl/hmdm.p12"
    own tomcat:tomcat "${TOMCAT_DIR}/ssl/hmdm.p12"
    keytool -list \
        -keystore "${TOMCAT_DIR}/ssl/hmdm.p12" \
        -storetype PKCS12 \
        -storepass:env KEYSTORE_PASSWORD \
        -alias tomcat >/dev/null
fi

pg_wait=0
until PGPASSWORD="${SQL_PASS}" psql \
    -h "${SQL_HOST}" -p "${SQL_PORT}" -U "${SQL_USER}" -d "${SQL_BASE}" -c '\q' >/dev/null 2>&1; do
    if [ "${EXIT_FLAG}" -eq 1 ]; then
        echo "Termination signal received while waiting for PostgreSQL." >&2
        exit 0
    fi
    pg_wait=$((pg_wait + 5))
    if [ "${pg_wait}" -ge "${STARTUP_TIMEOUT_DB}" ]; then
        echo "FATAL: PostgreSQL at ${SQL_HOST}:${SQL_PORT} not reachable after ${STARTUP_TIMEOUT_DB}s" >&2
        exit 11
    fi
    echo "Waiting for PostgreSQL at ${SQL_HOST}:${SQL_PORT}..."
    sleep 5
done

if [ ! -f "${BASE_DIR}/init.sql" ] || [ "${FORCE_RECONFIGURE}" = true ]; then
    INIT_SQL_TMP=${BASE_DIR}/init.sql.tmp
    sed \
        -e "s|_ADMIN_EMAIL_|$(escape_sed_replace "${ADMIN_EMAIL}")|g" \
        -e "s|_HMDM_VERSION_|$(escape_sed_replace "${CLIENT_VERSION}")|g" \
        -e "s|_HMDM_VARIANT_|$(escape_sed_replace "${HMDM_VARIANT}")|g" \
        "/opt/hmdm/templates/sql/hmdm_init.${INSTALL_LANGUAGE}.sql" > "${INIT_SQL_TMP}"

    grep -oE "https://h-mdm.com/files/[^' ),]+" "${INIT_SQL_TMP}" | sort -u | while IFS= read -r APK_URL; do
        APK_NAME=${APK_URL##*/}
        if [ ! -f "${BASE_DIR}/files/${APK_NAME}" ] || [ "${FORCE_RECONFIGURE}" = true ]; then
            wget "${APK_URL}" -O "${BASE_DIR}/files/${APK_NAME}"
        fi
    done

    sed "s|https://h-mdm.com/files/|$(escape_sed_replace "${PUBLIC_PROTOCOL}://${BASE_DOMAIN}/files/")|g" "${INIT_SQL_TMP}" > "${BASE_DIR}/init.sql"
    rm -f "${INIT_SQL_TMP}"
    own tomcat:tomcat "${BASE_DIR}/init.sql"
    own -R tomcat:tomcat "${BASE_DIR}/files"
fi

if [ "${IS_ROOT}" -eq 1 ]; then
    exec gosu tomcat catalina.sh run
fi
exec catalina.sh run
