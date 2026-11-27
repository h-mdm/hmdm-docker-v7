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

## 4. Run the migration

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
