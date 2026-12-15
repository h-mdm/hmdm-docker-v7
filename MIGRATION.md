# HMDM V5 to V7 migration

The migration is performed on the same Docker server where V5 is running. The script upgrades PostgreSQL 12 to PostgreSQL 16, copies the HMDM data and starts V7. V5 remains stopped after the migration.

## 1. Create a full backup

Before starting, create and verify a full server backup. At minimum, preserve:

- the V5 `.env` file;
- `/opt/hmdm-docker/volumes/`;
- the complete server or VM snapshot.

Do not remove the V5 project or its volumes until V7 has been verified.

## 2. Install the required software

Install the required packages on an Ubuntu or Debian Docker server:

```bash
sudo apt update
sudo apt install -y docker.io docker-compose-v2 git rsync lsof util-linux
sudo systemctl enable --now docker
```

Allow the current user to use Docker without `sudo`:

```bash
sudo usermod -aG docker "$USER"
```

Log out and log in again so the group membership takes effect. Then verify the installation:

```bash
docker --version
docker compose version
git --version
rsync --version
git -C /opt/hmdm-docker-v7 status
```

The migration script requires the `docker compose` command. The old `docker-compose` command alone is not sufficient.

## 3. Prepare the V7 project

The V5 and V7 projects must be available on the same server. If V5 is in `/opt/hmdm-docker`, clone V7 into `/opt/hmdm-docker-v7`:

```bash
git clone https://github.com/h-mdm/hmdm-docker-v7.git /opt/hmdm-docker-v7
cd /opt/hmdm-docker-v7
cp .env.example .env
```

### Configure the `.env` file

Edit `/opt/hmdm-docker-v7/.env` and set:

- set the V7 image and HMDM download parameters;
- use the same `SQL_BASE`, `SQL_USER` and `SQL_PASS` values as V5;
- set the certificate mode to the same mode used by V5;
- set `BASE_DOMAIN`, `PROTOCOL` and the HMDM ports.

Use simple unquoted `KEY=value` entries in `.env`.

Do not use spaces around `=`, surrounding quotes, or inline comments for
values read by the migration script. For example:

```env
SQL_USER=hmdm
SQL_PASS=secret
CERT_MODE=letsencrypt
```

Copy `SQL_BASE`, `SQL_USER` and `SQL_PASS` from the V5 `.env` without changing
their values or format.

The target V7 directories must not exist before migration:

```text
/opt/hmdm-docker-v7/volumes/db
/opt/hmdm-docker-v7/volumes/hmdm-config
/opt/hmdm-docker-v7/volumes/work
/opt/hmdm-docker-v7/volumes/letsencrypt
```

### Certificate modes

For the default Let's Encrypt configuration:

```env
CERT_MODE=letsencrypt
PROTOCOL=https
HMDM_PORT=443
HMDM_CONTAINER_PORT=8443
HTTPS_LETSENCRYPT=true
```

For a custom certificate:

```env
CERT_MODE=custom
PROTOCOL=https
HMDM_PORT=443
HMDM_CONTAINER_PORT=8443
HTTPS_LETSENCRYPT=false
HTTPS_CERT_PATH=/etc/letsencrypt/live/<domain>
```

Ensure that `cert.pem`, `fullchain.pem` and `privkey.pem` exist in the corresponding V5 certificate directory.

For HTTP by local IP:

```env
CERT_MODE=http
PROTOCOL=http
HMDM_PORT=80
HMDM_CONTAINER_PORT=8080
```

### Data copied from V5

The migration copies the V5 PostgreSQL database, `ROOT.xml`, uploaded files
from `volumes/work/files`, plugin data from `volumes/work/plugins`, email
templates from `volumes/work/emails`, and the certificate directory.

Runtime cache, logs, the generated `init.sql`, and the old `ROOT.war` are
intentionally not copied. V7 recreates them using its own configuration and
WAR file.

If custom files were stored directly under `volumes/work`, back them up
separately before migration.

### Free disk space

Before starting, verify that enough free space is available on all relevant
filesystems for:

- a copy of the PostgreSQL 12 data directory;
- the temporary PostgreSQL 16 cluster;
- the migrated V7 volumes;
- Docker images and the temporary migration image;
- application files and certificates.

The script performs only an approximate preflight check. The operator is
responsible for ensuring sufficient free space in the migration workspace,
the V7 project filesystem and Docker storage. Keep a substantial reserve
beyond the currently used size of the V5 database and application volumes.

## 4. Run the migration

The source V5 instance must be a working installation using the standard
project layout and PostgreSQL 12. Verify its external access, DNS, firewall,
published ports and certificates before migration. These infrastructure
settings are expected to remain valid for the migrated V7 instance.

For the preflight check, stop V5 first:

```bash
cd /opt/hmdm-docker
docker compose down
```

Run the compatibility check:

```bash
cd /opt/hmdm-docker-v7
bash ./migrateUpgradev5tov7.sh \
  /opt/hmdm-docker \
  /opt/hmdm-docker-v7 \
  --check
```

If the check succeeds, start the migration:

```bash
bash ./migrateUpgradev5tov7.sh \
  /opt/hmdm-docker \
  /opt/hmdm-docker-v7
```

When the script asks for confirmation, type exactly:

```text
MIGRATE
```

The script copies existing certificates and does not require a separate Certbot command. In Let's Encrypt mode, the Compose startup uses `--keep-until-expiring`, so a valid copied certificate is not replaced unnecessarily.

## 5. Verify V7

```bash
cd /opt/hmdm-docker-v7
docker compose ps
docker compose logs --tail=200 hmdm
```

Verify that the web interface, database connection, existing settings and devices are available. Keep the V5 backup and migration workspace until verification and rollback are no longer required.

## 6. Applying post-migration configuration

`ROOT.xml` is copied from V5 as-is and is **not** regenerated on the first V7
start. New environment variables added since V5 (SMTP, reverse proxy,
`PUBLIC_PROTOCOL`, `SECURE_ENROLLMENT`, MQTT port) therefore only take effect
after you explicitly regenerate the configuration. To do that, back up
`ROOT.xml`, the emails directory and the installed WAR, set
`FORCE_RECONFIGURE=true`, restart once, then set `FORCE_RECONFIGURE` back to
empty.

## 7. Migrating Compose data into Kubernetes PVCs

When moving the migrated Compose volumes into a Kubernetes PVC, keep the owner
`UID/GID 999` (`tomcat`) and mount `files`, `plugins` and `emails` under the
same paths (`/usr/local/tomcat/work/...`). Set `fsGroup: 999` in the Pod
securityContext; on stricter CSI drivers create the subdirectories with a
non-root initContainer (see `kubernetes/README.md`).
