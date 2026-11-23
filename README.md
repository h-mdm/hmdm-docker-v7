# Docker image for Headwind MDM

Headwind MDM is an open source mobile device management software for Android 
devices. It has been originally designed for Ubuntu Linux. This image helps
to run Headwind MDM on any Linux.

Headwind MDM project URL: https://h-mdm.com

## TL;DR

For a quick start, proceed directly to the ["Running with the most common options by Docker Compose"](#quickstart) section.

## Summary

The image is based on Ubuntu 24.04 and Tomcat 11.

It doesn't include PostgreSQL and certbot, so they need to be started in
separate containers or on the host machine.

As an alternative, you can use docker-compose to run Headwind MDM and all 
required packages (certbot, PostgreSQL) on a fresh virtual machine with the 
most common options (see below).

## Building the image from the source code

Before building the image, review the default variables (in particular the 
Headwind MDM URL) in the Dockerfile and change them if required.

The build command is:

    docker build -t headwindmdm/hmdm:7.0.3 .

## Prerequisites

1. Create the PostgreSQL database for Headwind MDM, and use the environment
variables SQL_HOST, SQL_BASE, SQL_USER, SQL_PASS to define the database access
credentials.

Default values are: SQL_HOST=localhost, SQL_BASE=hmdm, SQL_USER=hmdm,
SQL_PASS=topsecret

2. If you want to use HTTPS, install certbot and generate the certificate for
the domain where Headwind MDM should be installed.

    certbot certonly --standalone --force-renewal -d mdm.your-domain.com 

## Running the Docker container

**Works with the external PostgreSQL database only. Default database installation on localhost DOES NOT WORK!**

**Please set up your domain name when running Headwind MDM!**

To create the container, use the command:

    docker run -d -p 443:8443 -p 31000:31000 -e SQL_HOST=database.host -e SQL_BASE=hmdm -e SQL_USER=hmdm -e SQL_PASS=password -e BASE_DOMAIN=mdm.your-domain.com -v /etc/letsencrypt:/etc/letsencrypt -v $(pwd)/volumes/work:/usr/local/tomcat/work --name="hmdm" headwindmdm/hmdm:7.0.3

If everything is fine, Headwind MDM will become available via the url 
`https://mdm.your-domain.com` in a few seconds. 

To view logs, use the command:

    docker logs hmdm

Stop and start the container:

    docker stop hmdm
    docker start hmdm

Connect to the container for debugging:

    docker exec -it hmdm /bin/bash

## Configuration of Headwind MDM

The container is configured by the environment variables.

The full list of variables can be found in the Dockerfile.

## First start and subsequent starts

At first start, Headwind MDM performs the initialization:

  - Creates the config files using the environment
  - Initializes the database
  - Converts the LetsEncrypt's (or your own) SSL certificates to a JKS keystore

Subsequent starts of the container skip this step, but you can force the
configuration renewal by setting the following environment variable:

FORCE_RECONFIGURE=true

When this variable is set to true, the configuration is always re-created by the
Headwind MDM entry point script. 

<a id="quickstart"></a>
## Running with the most common options by Docker Compose

Docker-Compose requires just two files to start Headwind MDM: 
    .env
    docker-compose.yaml

For a simple start of Headwind MDM on a fresh virtual machine, run the 
following commands.

    apt install -y docker-compose
    cd hmdm-docker-v7
    cp .env.example .env
    vim .env              # Replace ADMIN_EMAIL and BASE_DOMAIN to your values
    docker-compose up

The command `docker-compose up` will start Headwind MDM in the interactive 
mode where you can easily trace and fix errors.

Once Headwind MDM start is successful, you can start it in the background
(detached) mode by using the command:

    docker-compose up -d

To view logs, use the command:

    docker-compose logs hmdm -f

To stop (but not remove) the service, use the command:

    docker-compose stop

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

    docker-compose restart hmdm
	
Notice: using start and stop instead of restart WILL NOT run the update.

In the browser, reload the Headwind MDM web application (Ctrl-F5 in Chrome), 
and check the version through **admin -> About**. If you still see the old 
version, try clearing the browser cache.

To update both Headwind MDM and Tomcat services, compare the version of the 
hmdm container in docker-compose.yaml with the latest tag at 
https://github.com/h-mdm/hmdm-docker. 

If your version is outdated, update the version number in docker-compose.yaml 
and pull the changes:

    docker-compose up -d

## Attaching to the container

You may need to attach to the container to change the Headwind MDM configuration
in order to adjust some advanced settings.

To find the container ID, use the command

    docker ps

Find the container ID of the image headwindmdm/hmdm:7.0.3, then run the command

    docker exec -it containerid /bin/bash

For example:

    docker exec -it e81d47acec21 /bin/bash

Notice: the container needs to be started before attaching to it.

## Resetting the container

If something goes wrong, you may wish to reset the container and reinstall it 
from scratch. The command 

    docker-compose down
    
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

## Configuring Headwind MDM

The Headwind MDM config file is mapped to `volumes/hmdm-config/ROOT.xml`. 

Restarting the container applies the changes. To avoid loss of changes, make sure 
the `FORCE_RECONFIGURE` flag is not set in the `.env` file (this flag forces 
the container to reset the XML config file to its default state).

## Using custom SSL certificates in Docker Compose

To use custom SSL certificates

- Comment out the whole certbot: section in docker-compose.yaml
- Create the subdirectory ./volumes/letsencrypt/live/your-domain.com/
- Copy the private key, certificate, and full certificate chain
- in the PEM (base64) format to that subdirectory. Use the following names:
- cert.pem, fullchain.pem, privkey.pem

## Running over HTTP by IP for testing

HTTPS with Let's Encrypt remains the default setup. Use this temporary mode only when testing without a DNS name or when Let's Encrypt is rate-limited.

1. In `.env`, set `BASE_DOMAIN` to the IP address used to open HMDM. If the server is behind NAT, set `LOCAL_IP` to its private address.
2. Set `PROTOCOL=http` and `HTTPS_LETSENCRYPT=false`.
3. In `docker-compose.yaml`, comment out the entire `certbot` service.
4. In the `hmdm` service, replace `443:8443` with `80:8080` and remove the `depends_on` entry for `certbot`.
5. In the `postgresql` service, remove or comment out the `5432:5432` port mapping. The application connects to PostgreSQL over the internal Compose network.
6. Start or recreate the services with `docker compose up -d`, then open `http://<server-ip>/`.

To return to the default HTTPS setup, restore `PROTOCOL=https`, `HTTPS_LETSENCRYPT=true`, the `443:8443` mapping, the Certbot service and the HMDM dependency on it. Keep the database and application-data volumes when recreating containers; do not use `docker compose down -v`.




# Headwind MDM V7 Community Docker image

This project contains the complete V7 runtime image and the Compose files for a clean Ubuntu 24.04 installation. The WAR and APK files are supplied separately and are not compiled into this image.

## Building the image locally

Build the image directly from this directory:

```sh
docker build -t freepoint360/hmdm:7.04.5.02-ubuntu24-tomcat11 .
```

The Dockerfile builds Ubuntu 24.04, installs Java 21 and Tomcat 11, and copies the V7 libraries and runtime templates from this directory. It does not require the previously published `7.04.5.01` image or access to Docker Hub for the HMDM base image.

## Installation

Install Docker and Docker Compose V2 on Ubuntu 24.04, then copy this directory to `/opt/hmdm-docker`:

```sh
sudo apt update
sudo apt install -y docker.io docker-compose-v2
sudo systemctl enable --now docker

docker compose version
cp .env.example .env
```

Set `HMDM_IMAGE`, `BASE_DOMAIN`, database values, `SHARED_SECRET`, and `HMDM_URL` in `.env`. `HMDM_URL` must point to the already-built Community V7 WAR. Keep `HMDM_VARIANT=os` and leave `DOWNLOAD_CREDENTIALS` empty for Community.

To upgrade an existing Community installation to Premium, update `SHARED_SECRET`, set `HMDM_VARIANT=master`, set the supplied `DOWNLOAD_CREDENTIALS` and Premium `HMDM_URL`, set `FORCE_RECONFIGURE=true`, then recreate the containers. The PostgreSQL and application-data volumes must be retained. Set `FORCE_RECONFIGURE=false` after the upgrade and restart the containers.

Start the services:

```sh
docker compose up -d
```

Follow the application log:

```sh
docker compose logs -f hmdm
```

The PostgreSQL data and application data are stored under `volumes/`. Do not use `docker-compose down -v` when the data must be retained.

## Running over HTTP by IP for testing

HTTPS with Let's Encrypt is the default configuration. Use the following temporary changes only when testing without a DNS name or when Let's Encrypt is rate-limited.

1. In `.env`, set `BASE_DOMAIN` to the IP address used to open HMDM. If the server is behind NAT, set `LOCAL_IP` to the server's private address.
2. Set `PROTOCOL=http` and `HTTPS_LETSENCRYPT=false`.
3. In `docker-compose.yaml`, comment out the entire `certbot` service.
4. In the `hmdm` service, replace `443:8443` with `80:8080` and make sure it has no `depends_on` entry for `certbot`.
5. In the `postgresql` service, remove or comment out the host port mapping `5432:5432`. HMDM still reaches PostgreSQL through the internal Compose network.
6. Start or recreate the services with `docker compose up -d` and open `http://<server-ip>/`.

After the test, restore `PROTOCOL=https`, `HTTPS_LETSENCRYPT=true`, the HTTPS port mapping, the `certbot` service and its dependency before returning to the default HTTPS setup. Do not run `docker compose down -v` when existing database or application data must be retained.
