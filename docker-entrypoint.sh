#!/bin/sh
set -eu

: "${HMDM_URL:?HMDM_URL must be set}"
: "${BASE_DOMAIN:?BASE_DOMAIN must be set}"
: "${SHARED_SECRET:?SHARED_SECRET must be set}"

TOMCAT_DIR=${CATALINA_HOME}
BASE_DIR=${TOMCAT_DIR}/work
CACHE_DIR=${BASE_DIR}/cache
WEBAPPS_DIR=${TOMCAT_DIR}/webapps
CONFIG_DIR=${TOMCAT_DIR}/conf/Catalina/localhost
FORCE_RECONFIGURE=${FORCE_RECONFIGURE:-}
INSTALL_LANGUAGE=${INSTALL_LANGUAGE:-en}
WAR_NAME=$(basename "${HMDM_URL%%\?*}")
CACHED_WAR=${CACHE_DIR}/${WAR_NAME}
INSTALLED_WAR=${WEBAPPS_DIR}/ROOT.war
INSTALLED_ROOT=${WEBAPPS_DIR}/ROOT

if [ "${INSTALL_LANGUAGE}" != ru ]; then
    INSTALL_LANGUAGE=en
fi

mkdir -p "${CACHE_DIR}" "${BASE_DIR}/files" "${BASE_DIR}/plugins" "${BASE_DIR}/logs" "${CONFIG_DIR}" "${TOMCAT_DIR}/ssl"

if [ -n "${LOCAL_IP:-}" ]; then
    if ! grep -q "[[:space:]]${BASE_DOMAIN}\([[:space:]]\|$\)" /etc/hosts || [ "${FORCE_RECONFIGURE}" = true ]; then
        HOSTS_TMP=/etc/hosts.tmp
        grep -v "[[:space:]]${BASE_DOMAIN}\([[:space:]]\|$\)" /etc/hosts > "${HOSTS_TMP}" || true
        printf '%s %s\n' "${LOCAL_IP}" "${BASE_DOMAIN}" >> "${HOSTS_TMP}"
        mv "${HOSTS_TMP}" /etc/hosts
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
    install -o tomcat -g tomcat -m 0644 "${UPDATE_WAR}" "${INSTALLED_WAR}"
    rm -f "${UPDATE_WAR}" "${UPDATE_MANIFEST}"
    WEB_UPDATE_APPLIED=true
fi

if [ ! -f "${CACHED_WAR}" ]; then
    if [ -n "${DOWNLOAD_CREDENTIALS}" ]; then
        # DOWNLOAD_CREDENTIALS retains the V5 command-line format for compatibility.
        # shellcheck disable=SC2086
        wget ${DOWNLOAD_CREDENTIALS} "${HMDM_URL}" -O "${CACHED_WAR}"
    else
        wget "${HMDM_URL}" -O "${CACHED_WAR}"
    fi
fi

if [ -z "${WEB_UPDATE_APPLIED}" ] && { [ ! -f "${INSTALLED_WAR}" ] || [ "${FORCE_RECONFIGURE}" = true ]; }; then
    rm -rf "${INSTALLED_ROOT}"
    install -o tomcat -g tomcat -m 0644 "${CACHED_WAR}" "${INSTALLED_WAR}"
fi

if [ -d /opt/hmdm/lib ]; then
    for library in /opt/hmdm/lib/*.jar; do
        install -o tomcat -g tomcat -m 0644 "${library}" "${TOMCAT_DIR}/lib/"
    done
fi

if [ ! -f "${BASE_DIR}/log4j-hmdm.xml" ] || [ "${FORCE_RECONFIGURE}" = true ]; then
    install -o tomcat -g tomcat -m 0644 /opt/hmdm/templates/conf/log4j_template.xml "${BASE_DIR}/log4j-hmdm.xml"
fi

if [ ! -f "${BASE_DIR}/emails/en/recovery_body.txt" ] || [ "${FORCE_RECONFIGURE}" = true ]; then
    rm -rf "${BASE_DIR}/emails"
    cp -R /opt/hmdm/templates/emails "${BASE_DIR}/emails"
    chown -R tomcat:tomcat "${BASE_DIR}/emails"
fi

if [ ! -f "${CONFIG_DIR}/ROOT.xml" ] || [ "${FORCE_RECONFIGURE}" = true ]; then
    sed \
        -e "s|_SQL_HOST_|${SQL_HOST}|g" \
        -e "s|_SQL_PORT_|${SQL_PORT}|g" \
        -e "s|_SQL_BASE_|${SQL_BASE}|g" \
        -e "s|_SQL_USER_|${SQL_USER}|g" \
        -e "s|_SQL_PASS_|${SQL_PASS}|g" \
        -e "s|_PROTOCOL_|${PROTOCOL}|g" \
        -e "s|_BASE_DOMAIN_|${BASE_DOMAIN}|g" \
        -e "s|_SHARED_SECRET_|${SHARED_SECRET}|g" \
        -e "s|_APK_TRUSTED_URL_|${APK_TRUSTED_URL:-https://h-mdm.com}|g" \
        -e "s|_LANGUAGE_|${INSTALL_LANGUAGE}|g" \
        /opt/hmdm/templates/conf/context_template.xml > "${CONFIG_DIR}/ROOT.xml"
    chown tomcat:tomcat "${CONFIG_DIR}/ROOT.xml"
fi

for directory in "${BASE_DIR}" "${CONFIG_DIR}" "${WEBAPPS_DIR}" "${TOMCAT_DIR}/logs"; do
    chown -R tomcat:tomcat "${directory}"
done

if [ "${PROTOCOL}" = https ]; then
    if [ "${HTTPS_LETSENCRYPT:-true}" = true ]; then
        CERT_PATH=/etc/letsencrypt/live/${BASE_DOMAIN}
        echo "Looking for SSL keys in ${CERT_PATH}..."
        until [ -f "${CERT_PATH}/${HTTPS_PRIVKEY}" ]; do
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
        -passout pass:123456
    mv "${TOMCAT_DIR}/ssl/hmdm.p12.tmp" "${TOMCAT_DIR}/ssl/hmdm.p12"
    chown tomcat:tomcat "${TOMCAT_DIR}/ssl/hmdm.p12"
    keytool -list \
        -keystore "${TOMCAT_DIR}/ssl/hmdm.p12" \
        -storetype PKCS12 \
        -storepass 123456 \
        -alias tomcat >/dev/null
fi

until PGPASSWORD="${SQL_PASS}" psql \
    -h "${SQL_HOST}" -p "${SQL_PORT}" -U "${SQL_USER}" -d "${SQL_BASE}" -c '\q' >/dev/null 2>&1; do
    echo "Waiting for PostgreSQL at ${SQL_HOST}:${SQL_PORT}..."
    sleep 5
done

if [ ! -f "${BASE_DIR}/init.sql" ] || [ "${FORCE_RECONFIGURE}" = true ]; then
    INIT_SQL_TMP=${BASE_DIR}/init.sql.tmp
    sed \
        -e "s|_ADMIN_EMAIL_|${ADMIN_EMAIL}|g" \
        -e "s|_HMDM_VERSION_|${CLIENT_VERSION}|g" \
        -e "s|_HMDM_VARIANT_|${HMDM_VARIANT}|g" \
        "/opt/hmdm/templates/sql/hmdm_init.${INSTALL_LANGUAGE}.sql" > "${INIT_SQL_TMP}"

    grep -oE "https://h-mdm.com/files/[^' ),]+" "${INIT_SQL_TMP}" | sort -u | while IFS= read -r APK_URL; do
        APK_NAME=${APK_URL##*/}
        if [ ! -f "${BASE_DIR}/files/${APK_NAME}" ] || [ "${FORCE_RECONFIGURE}" = true ]; then
            wget "${APK_URL}" -O "${BASE_DIR}/files/${APK_NAME}"
        fi
    done

    sed "s|https://h-mdm.com/files/|${PROTOCOL}://${BASE_DOMAIN}/files/|g" "${INIT_SQL_TMP}" > "${BASE_DIR}/init.sql"
    rm -f "${INIT_SQL_TMP}"
    chown tomcat:tomcat "${BASE_DIR}/init.sql"
    chown -R tomcat:tomcat "${BASE_DIR}/files"
fi

exec gosu tomcat catalina.sh run
