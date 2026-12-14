# syntax=docker/dockerfile:1
# check=skip=SecretsUsedInArgOrEnv

FROM maven:3.9.9-eclipse-temurin-21 AS runtime-libs
WORKDIR /build
COPY runtime-libs/pom.xml ./pom.xml
RUN mvn -B -ntp dependency:copy-dependencies \
    -DincludeScope=runtime \
    -DexcludeTransitive=true \
    -DoutputDirectory=/opt/hmdm/lib
COPY runtime-libs/runtime-libs.sha256 /tmp/runtime-libs.sha256
RUN cd /opt/hmdm/lib && sha256sum --check /tmp/runtime-libs.sha256

FROM tomcat:11.0.29-jdk21-temurin-noble

ENV HMDM_DIR=/opt/hmdm

# Set to 1 to force updating the config files
# If not set, they will be created only if there's no files
#ENV FORCE_RECONFIGURE=true
ENV FORCE_RECONFIGURE=

# Kubernetes mode: true = expect split PVC mounts and skip the /etc/hosts
# update. Empty (default) = Docker Compose behaviour.
ENV K8S_MODE=

# Available values: en, ru (en by default)
ENV INSTALL_LANGUAGE=en

#ENV ADMIN_EMAIL=

# Shared secret between the control panel and the mobile app. The default
# below is the open-source/community preset. For the Premium version, set the
# vendor-provided secret instead.
ENV SHARED_SECRET=changeme-C3z9vi54

ENV HMDM_VARIANT=os
ENV DOWNLOAD_CREDENTIALS=
ENV HMDM_URL=https://h-mdm.com/files/hmdm-7.06.1-$HMDM_VARIANT.war
# Optional SHA-256 of the WAR at HMDM_URL. Empty = skip verification.
ENV HMDM_URL_SHA256=
ENV CLIENT_VERSION=6.42

ENV SQL_HOST=postgresql
ENV SQL_PORT=5432
ENV SQL_BASE=hmdm
ENV SQL_USER=hmdm
# Sample password so a fresh install works out of the box; change it before
# production use (the entrypoint warns while this default is still in place).
ENV SQL_PASS=Ch@nGeMe

ENV PROTOCOL=https

# Scheme of the public URL (base.url, APK links). Empty = same as PROTOCOL.
# Set to https when TLS is terminated outside the container (e.g. at an Ingress).
ENV PUBLIC_PROTOCOL=
#ENV BASE_DOMAIN=your-domain.com

# Set this parameter to your local IP address
# if your server is behind the NAT
#ENV LOCAL_IP=172.31.91.82

# Comment it to use custom certificates
ENV HTTPS_LETSENCRYPT=true
# Mount the custom certificate path if custom certificates must be used
# ENV_HTTPS_CERT_PATH is the path to certificates and keys inside the container
#ENV HTTPS_CERT_PATH=/cert
ENV HTTPS_CERT_PATH=
ENV HTTPS_CERT=cert.pem
ENV HTTPS_FULLCHAIN=fullchain.pem
ENV HTTPS_PRIVKEY=privkey.pem

# Keystore password for the Tomcat PKCS12 keystore. Empty = generated randomly
# at every start.
ENV KEYSTORE_PASSWORD=

# SMTP settings for password recovery. Leave SMTP_HOST empty to disable SMTP.
ENV SMTP_HOST= \
    SMTP_PORT=587 \
    SMTP_SSL=0 \
    SMTP_STARTTLS=1 \
    SMTP_USERNAME= \
    SMTP_PASSWORD= \
    SMTP_FROM=

# HMDM MQTT endpoint port.
ENV MQTT_PORT=31000

# Trusted reverse proxy CIDRs and the client IP header (e.g. Kubernetes Ingress).
ENV PROXY_ADDRESSES= \
    PROXY_IP_HEADER=X-Forwarded-For

# Bounded startup waits in seconds before the entrypoint fails startup.
ENV STARTUP_TIMEOUT_DB=300 \
    STARTUP_TIMEOUT_CERT=120

# Require device configuration requests to be signed by the shared secret (1)
# or allow unsigned requests (0, default).
ENV SECURE_ENROLLMENT=0

# HMDM logging level: INFO (default), DEBUG, WARN, ERROR, TRACE, etc.
ENV LOG_LEVEL=INFO

RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
       aapt \
       ca-certificates \
       gosu \
       openssl \
       postgresql-client \
       wget \
       unzip \
    && rm -rf /var/lib/apt/lists/* \
    && (getent group tomcat >/dev/null || groupadd --system --gid 999 tomcat) \
    && (id tomcat >/dev/null 2>&1 || useradd --system --uid 999 --gid 999 --home-dir /usr/local/tomcat --shell /usr/sbin/nologin tomcat) \
    && test "$(id -u tomcat)" = 999 && test "$(id -g tomcat)" = 999 \
    && mkdir -p /opt/hmdm/templates /usr/local/tomcat/ssl \
    && rm -rf /usr/local/tomcat/webapps/* \
    && mkdir -p /usr/local/tomcat/conf/Catalina/localhost /usr/local/tomcat/work/cache

COPY --from=runtime-libs --chmod=0644 /opt/hmdm/lib/ /usr/local/tomcat/lib/
COPY templates/ /opt/hmdm/templates/
COPY --chmod=0755 docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
COPY --chmod=0755 healthcheck.sh /usr/local/bin/healthcheck.sh

# Tomcat only reads /opt/hmdm and the base Tomcat tree; chown just the paths it
# writes to. A recursive chown over the whole tree would copy it into a new layer.
RUN chown -R tomcat:tomcat /usr/local/tomcat/conf/Catalina /usr/local/tomcat/logs \
        /usr/local/tomcat/temp /usr/local/tomcat/work /usr/local/tomcat/webapps \
        /usr/local/tomcat/ssl \
    && chown tomcat:tomcat /usr/local/tomcat/conf /usr/local/tomcat/conf/server.xml

EXPOSE 8080 8443 31000

# The start period covers WAR download and HMDM initialization before the
# health check begins counting failures.
HEALTHCHECK --interval=30s --timeout=10s --start-period=300s --retries=5 \
    CMD /usr/local/bin/healthcheck.sh

WORKDIR /usr/local/tomcat
ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]