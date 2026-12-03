# syntax=docker/dockerfile:1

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

# Available values: en, ru (en by default)
ENV INSTALL_LANGUAGE=en

#ENV ADMIN_EMAIL=

# Different for open source and premium versions!
ENV SHARED_SECRET=changeme-C3z9vi54

ENV HMDM_VARIANT=os
ENV DOWNLOAD_CREDENTIALS=
ENV HMDM_URL=https://h-mdm.com/files/hmdm-7.05.2-$HMDM_VARIANT.war
ENV CLIENT_VERSION=6.40

ENV SQL_HOST=postgresql
ENV SQL_PORT=5432
ENV SQL_BASE=hmdm
ENV SQL_USER=hmdm
ENV SQL_PASS=Ch@nGeMe

ENV PROTOCOL=https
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
    && useradd --system --home-dir /usr/local/tomcat --shell /usr/sbin/nologin tomcat \
    && mkdir -p /opt/hmdm/templates /usr/local/tomcat/ssl \
    && rm -rf /usr/local/tomcat/webapps/* \
    && mkdir -p /usr/local/tomcat/conf/Catalina/localhost /usr/local/tomcat/work/cache \
    && chown -R tomcat:tomcat /usr/local/tomcat /opt/hmdm

COPY --from=runtime-libs /opt/hmdm/lib/ /opt/hmdm/lib/
COPY templates/ /opt/hmdm/templates/
COPY server.xml /usr/local/tomcat/conf/server.xml
COPY docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
COPY update-web-app-docker.sh /opt/hmdm/update-web-app-docker.sh

RUN chmod 0755 /usr/local/bin/docker-entrypoint.sh /opt/hmdm/update-web-app-docker.sh \
    && chown -R tomcat:tomcat /opt/hmdm /usr/local/tomcat

EXPOSE 8080 8443 31000

WORKDIR /usr/local/tomcat
ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]