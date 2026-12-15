# Docker image for Headwind MDM

Headwind MDM is an open source mobile device management software for Android 
devices. It has been originally designed for Ubuntu Linux. This image helps
to run Headwind MDM on any Linux.

Headwind MDM project URL: https://h-mdm.com

## Summary

The image is based on Ubuntu 24.04 and Tomcat 11.

The Compose stack includes HMDM, PostgreSQL and Certbot in separate
containers. PostgreSQL and Certbot do not need to be installed on the host.

The Compose stack runs Headwind MDM with PostgreSQL and Certbot on a fresh
virtual machine using the most common options described below.

## Building the image from the source code

Before building the image, review the default variables (in particular the 
Headwind MDM URL) in the Dockerfile and change them if required.

The build requires BuildKit (the Dockerfile uses `COPY --chmod`). On modern
Docker this is the default; on older setups use `DOCKER_BUILDKIT=1`.

    DOCKER_BUILDKIT=1 docker build -t headwindmdm/hmdm:7.06.1.14-ubuntu24-tomcat11 .

## Prerequisites

Install Docker Engine and Docker Compose V2. Configure the required database,
domain and certificate settings in `.env`.

PostgreSQL and Certbot are started automatically by Docker Compose. No
PostgreSQL or Certbot installation on the host is required.

<a id="quickstart"></a>
## Running the Docker Compose stack

V7 runs as a Compose stack with separate containers for HMDM, PostgreSQL and
Certbot. HMDM connects to PostgreSQL through the internal Docker network using
the service name `postgresql`.

Configure `.env`, then start all services:

```bash
docker compose up -d
```

Check the service status and logs:

```bash
docker compose ps
docker compose logs --tail=200 hmdm
```

Application logs (HMDM and Tomcat) go to stdout and appear in
`docker compose logs`. HTTP access logs are written to a file inside the
container (standard Tomcat behaviour):

```bash
docker compose exec hmdm tail -f /usr/local/tomcat/logs/localhost_access_log.$(date +%Y-%m-%d).txt
```

The web interface is available at the configured HTTPS or HTTP address.

To stop the services without deleting their data:

```bash
docker compose stop
```

## Configuration of Headwind MDM

Configure the HMDM container through the `.env` file. Start with
`.env.example` and update the database, domain, application, port and
certificate settings for your installation.

Do not edit `docker-compose.yaml` to change certificate modes or ports.

## First start and subsequent starts

On the first start, HMDM:

- creates the configuration files from `.env`;
- initializes the database;
- creates the Java keystore when HTTPS certificates are configured.

On subsequent starts, the existing configuration is preserved.

Use `FORCE_RECONFIGURE=true` only when you intentionally need to recreate
the HMDM configuration. Set it back to empty or `false` afterwards, then
restart the service. Keeping it enabled may overwrite application settings.

## Using this Docker container with the Premium version

To run Premium version, you need to change the HMDM_VARIANT, DOWNLOAD_CREDENTIALS
and HMDM_URL variables in the .env file. To get the trial URLs, credentials and
license keys, please fill the form at

https://h-mdm.com/contact-us/

## Updating the software

To update Headwind MDM web panel, sign in, and download the new version through
**admin -> check for updates** (click "Update" to download updates).

Once the update is downloaded, restart the container - it should install the 
new version.

    docker compose restart hmdm
	
Notice: using start and stop instead of restart WILL NOT run the update.

In the browser, reload the Headwind MDM web application (Ctrl-F5 in Chrome), 
and check the version through **admin -> About**. If you still see the old 
version, try clearing the browser cache.

To update the HMDM and Tomcat image, update the `HMDM_IMAGE` value in `.env`
with the required image tag, then pull and recreate the HMDM service:

```bash
docker compose pull hmdm
docker compose up -d
```

## Attaching to the container

To open a shell inside the running HMDM container:

```bash
docker compose exec hmdm /bin/bash
```

The HMDM service must be running before using this command.

## Resetting the container

If something goes wrong, you may wish to reset the container and reinstall it 
from scratch. The command 

    docker compose down
    
may not be enough, as it doesn't clear the downloaded files and initialized 
database.

To wipe all data, remove all entries in the `volumes` subdirectory:

    rm -rf volumes/db volumes/work
    
(we recommend to keep the `volumes/letsencrypt` subdirectory to avoid problems
with exceeding the LetsEncrypt certificate generation threshold).

There is also an interactive script removing the data:

    ./remove-all.sh

As an alternative, you can set the parameter in the .env file:

    FORCE_RECONFIGURE=true
    
Important: this parameter should be unset after the initial setup, otherwise
you may lose the application settings.

## Advanced configuration

The HMDM configuration file is stored at
`volumes/hmdm-config/ROOT.xml`.

After editing this file, restart HMDM:

```bash
docker compose restart hmdm
```

Do not set `FORCE_RECONFIGURE=true` when preserving manual changes to
`ROOT.xml`, because the entrypoint may recreate the file.

## Certificate modes

The certificate mode is configured in `.env`. Do not edit `docker-compose.yaml` to switch modes. Start the services with:

```bash
docker compose up -d
```

### Let's Encrypt (default)

```env
CERT_MODE=letsencrypt
PROTOCOL=https
HMDM_PORT=443
HMDM_CONTAINER_PORT=8443
HTTPS_LETSENCRYPT=true
```

Set `ADMIN_EMAIL` and `BASE_DOMAIN` to valid values. Certbot runs in a container and stores certificates in `volumes/letsencrypt`. The Compose configuration uses `--keep-until-expiring`, so an existing valid certificate is not unnecessarily replaced.

For Let's Encrypt standalone certificate issuance, host port 80 must be
available. Stop nginx, Apache, or any other HTTP service that is listening on
port 80 before starting the Compose stack. These services can be started again
after Certbot obtains or renews the certificate.

Check whether port 80 is occupied:

```bash
sudo ss -ltnp | grep ':80 '
```

If the command returns a listening process, stop that service before running:

```bash
docker compose up -d
```

### Custom certificate

```env
CERT_MODE=custom
PROTOCOL=https
HMDM_PORT=443
HMDM_CONTAINER_PORT=8443
HTTPS_LETSENCRYPT=false
HTTPS_CERT_PATH=/etc/letsencrypt/live/<domain>
HTTPS_CERT=cert.pem
HTTPS_FULLCHAIN=fullchain.pem
HTTPS_PRIVKEY=privkey.pem
```

Create the matching directory under `volumes/letsencrypt` and place `cert.pem`, `fullchain.pem` and `privkey.pem` there. The certificate files must be in PEM format.

### HTTP by local IP

```env
CERT_MODE=http
PROTOCOL=http
HMDM_PORT=80
HMDM_CONTAINER_PORT=8080
BASE_DOMAIN=<server-ip>
```

Certificate files are not required in HTTP mode. If the server is behind NAT, set `LOCAL_IP` to its private address. Open HMDM at `http://<server-ip>/` after starting the services.

Keep the database and application-data volumes when recreating containers. Do not use `docker compose down -v` unless you intend to delete them.

## Kubernetes / k3s

Kubernetes manifests live under `kubernetes/` (see `kubernetes/README.md` for
the layout, prerequisites and applying instructions). The image is dual-mode:
it runs as root under Docker Compose (bind mounts and migrated V5 data need
`chown`) and as the non-root `tomcat` user (UID/GID 999) under Kubernetes
(`runAsNonRoot: true`, Pod Security Standard `restricted`).

For k3s, apply the `kubernetes/overlays/k3s` overlay, which uses Traefik for
ingress, cert-manager for TLS, and servicelb for MQTT.

`update-web-app-docker.sh` is a manual host utility for a web-panel WAR update;
it is not copied into the image and is not used by the entrypoint (the
entrypoint applies the `hmdm_web_update_manifest.txt` itself).




