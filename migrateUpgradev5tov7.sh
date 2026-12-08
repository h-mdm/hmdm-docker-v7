#!/usr/bin/env bash
set -Eeuo pipefail

# Physical V5 to V7 migration using Docker and pg_upgrade:
# 1. Validate both projects and confirm a separate backup exists.
# 2. Stop V5 without deleting volumes, then copy its offline cluster.
# 3. Run pg_upgrade in a temporary Docker image and validate PostgreSQL 16.
# 4. Install the migrated database and V5 application files into V7.
# 5. Start PostgreSQL V7, verify it, then start the complete V7 stack.
#
# The script never modifies V5 data. Its Compose project is stopped only after
# the operator explicitly confirms the backup and migration.

usage() {
  cat >&2 <<'EOF'
Usage:
  migrateUpgradev5tov7.sh <v5-project-directory> <v7-project-directory> [--check]

The script runs on the Docker host. It discovers PostgreSQL 12 and 16 images
from the V5 and V7 Compose files and runs pg_upgrade in a temporary migration
image. No PostgreSQL binaries need to be installed on the host.

The normal run asks for confirmation, stops the V5 Compose project, upgrades
its database, installs the result in V7, starts PostgreSQL V7, verifies it, and
then starts the complete V7 Compose project. The V7 .env is retained; its SQL
credentials must match the V5 .env.

--check runs pg_upgrade preflight validation without stopping V5 or starting V7.

Environment:
  WORK_DIR       migration workspace (default: /var/lib/hmdm-pg-upgrade)
EOF
}

fail() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

warn() {
  printf 'WARNING: %s\n' "$*" >&2
}

dotenv_value() {
  local file=$1 key=$2
  awk -F= -v key="$key" '$1 == key {sub(/^[^=]*=/, ""); print; exit}' "$file"
}

# Match containers by mounted source path, not by container or Compose name.
project_is_running() {
  local project=$1 container source
  while read -r container; do
    [[ -n "$container" ]] || continue
    while read -r source; do
      if [[ "$source" == "$project/volumes" || "$source" == "$project/volumes/"* ]]; then
        return 0
      fi
    done < <(docker inspect --format '{{range .Mounts}}{{println .Source}}{{end}}' "$container" 2>/dev/null || true)
  done < <(docker ps -q)
  return 1
}

source_db_in_use() {
  local directory=$1
  if command -v lsof >/dev/null 2>&1; then
    lsof -Fn +D "$directory" 2>/dev/null | grep -q '^p'
  else
    fuser -s "$directory"
  fi
}

# Run the old cluster briefly inside the migration image to read database locale
# metadata; pg_controldata does not expose LC_COLLATE or LC_CTYPE.
source_cluster_metadata() {
  docker_shell '\
    set -eu
    export LD_LIBRARY_PATH=/opt/postgresql12/lib:/opt/postgresql12/lib/postgresql
    /opt/postgresql12/bin/pg_ctl -D /migration/old \
      -o "-c listen_addresses= -c unix_socket_directories=/migration/socket -c port=55432" \
      -w start >/dev/null 2>&1
    trap "/opt/postgresql12/bin/pg_ctl -D /migration/old -m fast -w stop" EXIT
    /opt/postgresql12/bin/psql -X -A -t -F "|" -h /migration/socket -p 55432 \
      -U "$1" -d "$2" \
      -c "SELECT pg_encoding_to_char(encoding), datcollate, datctype FROM pg_database WHERE datname = current_database()" \
  ' "$SOURCE_DB_USER" "$SOURCE_DB_NAME"
}

# Run a command with the target image's postgres user and all migration mounts.
docker_exec() {
  local entrypoint=$1
  shift
  docker run --rm --network none \
    --user "$TARGET_UID:$TARGET_GID" \
    --workdir /tmp \
    --mount "type=bind,src=$OLD_DB,dst=/migration/old" \
    --mount "type=bind,src=$NEW_DB,dst=/migration/new" \
    --mount "type=bind,src=$SOCKET_DIR,dst=/migration/socket" \
    --mount "type=bind,src=$WORK_DIR,dst=/migration/work" \
    --entrypoint "$entrypoint" "$MIGRATION_IMAGE" "$@"
}

# Run PostgreSQL 12 tools with only their copied libraries in the search path.
docker_old_exec() {
  local entrypoint=$1
  shift
  docker run --rm --network none \
    --env LD_LIBRARY_PATH=/opt/postgresql12/lib:/opt/postgresql12/lib/postgresql \
    --user "$TARGET_UID:$TARGET_GID" \
    --mount "type=bind,src=$OLD_DB,dst=/migration/old" \
    --mount "type=bind,src=$NEW_DB,dst=/migration/new" \
    --mount "type=bind,src=$SOCKET_DIR,dst=/migration/socket" \
    --mount "type=bind,src=$WORK_DIR,dst=/migration/work" \
    --entrypoint "$entrypoint" "$MIGRATION_IMAGE" "$@"
}

# Run a short validation script inside one container so the temporary database
# remains alive for the entire sequence of start, query, and stop operations.
docker_shell() {
  local command=$1
  shift
  docker run --rm --network none \
    --user "$TARGET_UID:$TARGET_GID" \
    --workdir /migration/work \
    --mount "type=bind,src=$OLD_DB,dst=/migration/old" \
    --mount "type=bind,src=$NEW_DB,dst=/migration/new" \
    --mount "type=bind,src=$SOCKET_DIR,dst=/migration/socket" \
    --mount "type=bind,src=$WORK_DIR,dst=/migration/work" \
    --entrypoint /bin/sh "$MIGRATION_IMAGE" -c "$command" sh "$@"
}

[[ $# -ge 2 && $# -le 3 ]] || { usage; exit 2; }

SOURCE_PROJECT=$(realpath "$1")
TARGET_PROJECT=$(realpath -m "$2")
CHECK_ONLY=${3:-}
WORK_DIR=${WORK_DIR:-/var/lib/hmdm-pg-upgrade}
SOURCE_DB="$SOURCE_PROJECT/volumes/db"
TARGET_VOLUMES="$TARGET_PROJECT/volumes"
TARGET_DB="$TARGET_VOLUMES/db"
MIGRATION_STAGE="$TARGET_PROJECT/.pg-upgrade-stage-$$"
OLD_DB="$WORK_DIR/old"
NEW_DB="$WORK_DIR/new"
SOCKET_DIR="$WORK_DIR/socket"
BUILD_CONTEXT="$WORK_DIR/image"
MIGRATION_IMAGE="hmdm-pg-upgrade:$$"
EXTRACT_CONTAINER="hmdm-pg-upgrade-extract-$$"

command -v realpath >/dev/null || fail 'realpath is required'
command -v rsync >/dev/null || fail 'rsync is required'
command -v install >/dev/null || fail 'install is required'
command -v docker >/dev/null || fail 'docker is required'
command -v fuser >/dev/null || fail 'fuser is required to verify that the source data directory is unused'
if docker compose version >/dev/null 2>&1; then
  COMPOSE=(docker compose)
else
  fail 'Docker Compose V2 is required; install the Compose plugin and use "docker compose" (the legacy docker-compose command cannot parse the V7 Compose file)'
fi
compose() {
  local project=$1 file=$2
  shift 2
  (cd "$project" && "${COMPOSE[@]}" -f "$file" "$@")
}

compose_service_image() {
  local project=$1 file=$2 service=$3
  compose "$project" "$file" config | awk -v service="$service" '
    $0 == "  " service ":" {inside=1; next}
    inside && $0 ~ /^  [A-Za-z0-9_.-]+:$/ {inside=0}
    inside && $1 == "image:" {print $2; exit}
  '
}

compose_file() {
  local project=$1
  if [[ -f "$project/docker-compose.yaml" ]]; then
    printf '%s\n' "$project/docker-compose.yaml"
  elif [[ -f "$project/docker-compose.yml" ]]; then
    printf '%s\n' "$project/docker-compose.yml"
  else
    fail "Compose file not found in $project"
  fi
}

compose_has_service() {
  local project=$1 file=$2 service=$3
  compose "$project" "$file" config | awk -v service="$service" '$0 == "  " service ":" {found=1} END {exit !found}'
}

certificate_mode() {
  local project=$1 env_file=$2 compose_file_path=$3 explicit protocol letsencrypt
  explicit=$(dotenv_value "$env_file" CERT_MODE)
  if [[ -n "$explicit" ]]; then
    case "$explicit" in
      letsencrypt|custom|http) printf '%s\n' "$explicit" ;;
      *) fail "$env_file CERT_MODE must be letsencrypt, custom, or http" ;;
    esac
    return
  fi
  protocol=$(dotenv_value "$env_file" PROTOCOL)
  letsencrypt=$(dotenv_value "$env_file" HTTPS_LETSENCRYPT)
  case "$protocol" in
    http) printf 'http\n' ;;
    https)
      if [[ "$letsencrypt" == true ]] || { [[ -z "$letsencrypt" ]] && compose_has_service "$project" "$compose_file_path" certbot; }; then
        printf 'letsencrypt\n'
      else
        printf 'custom\n'
      fi
      ;;
    *) fail "$env_file must define PROTOCOL as http or https" ;;
  esac
}

SOURCE_COMPOSE_FILE=$(compose_file "$SOURCE_PROJECT")
TARGET_COMPOSE_FILE=$(compose_file "$TARGET_PROJECT")

[[ -f "$SOURCE_PROJECT/.env" ]] || fail 'V5 .env not found'
[[ -f "$TARGET_PROJECT/.env" ]] || fail 'V7 .env not found'
SOURCE_CERT_MODE=$(certificate_mode "$SOURCE_PROJECT" "$SOURCE_PROJECT/.env" "$SOURCE_COMPOSE_FILE")
TARGET_CERT_MODE=$(certificate_mode "$TARGET_PROJECT" "$TARGET_PROJECT/.env" "$TARGET_COMPOSE_FILE")
[[ "$SOURCE_CERT_MODE" == "$TARGET_CERT_MODE" ]] || fail "V5 certificate mode ($SOURCE_CERT_MODE) and V7 CERT_MODE ($TARGET_CERT_MODE) differ"
TARGET_PROTOCOL=$(dotenv_value "$TARGET_PROJECT/.env" PROTOCOL)
TARGET_PORT=$(dotenv_value "$TARGET_PROJECT/.env" HMDM_PORT)
case "$TARGET_CERT_MODE" in
  http)
    [[ "$TARGET_PROTOCOL" == http ]] || fail 'V7 HTTP mode requires PROTOCOL=http'
    if [[ -n "$TARGET_PORT" && "$TARGET_PORT" != 80 ]]; then
      warn "PROTOCOL=http but HMDM_PORT=$TARGET_PORT (expected 80). Verify that the published port matches the protocol."
    fi
    ;;
  letsencrypt|custom)
    [[ "$TARGET_PROTOCOL" == https ]] || fail "V7 $TARGET_CERT_MODE mode requires PROTOCOL=https"
    if [[ -n "$TARGET_PORT" && "$TARGET_PORT" != 443 ]]; then
      warn "PROTOCOL=https but HMDM_PORT=$TARGET_PORT (expected 443). Verify that the published port matches the protocol."
    fi
    ;;
esac
[[ -d "$SOURCE_DB" && -f "$SOURCE_DB/PG_VERSION" ]] || fail "source database directory not found: $SOURCE_DB"
[[ "$(tr -d '[:space:]' < "$SOURCE_DB/PG_VERSION")" == 12 ]] || fail 'source database is not PostgreSQL 12'
[[ -f "$SOURCE_PROJECT/volumes/hmdm-config/ROOT.xml" ]] || fail 'V5 ROOT.xml not found'
[[ -d "$SOURCE_PROJECT/volumes/work/files" ]] || fail 'V5 work/files directory not found'
[[ ! -e "$TARGET_DB" ]] || fail "V7 database directory already exists: $TARGET_DB"
for directory in hmdm-config work letsencrypt; do
  [[ ! -e "$TARGET_VOLUMES/$directory" ]] || fail "V7 target application directory already exists: $TARGET_VOLUMES/$directory"
done
[[ ! -e "$MIGRATION_STAGE" ]] || fail "migration staging directory already exists: $MIGRATION_STAGE"
[[ ! -e "$WORK_DIR" ]] || fail "workspace already exists; use a new WORK_DIR: $WORK_DIR"
[[ "$CHECK_ONLY" == '' || "$CHECK_ONLY" == --check ]] || fail "unknown option: $CHECK_ONLY"

# The source must be offline for --check and before the physical copy. A normal
# migration stops it after the explicit confirmation below.
if [[ "$CHECK_ONLY" == --check ]]; then
  project_is_running "$SOURCE_PROJECT" && fail 'V5 containers using the source volumes are running'
  if source_db_in_use "$SOURCE_DB"; then
    fail "a process is still using the source database directory: $SOURCE_DB"
  fi
fi
project_is_running "$TARGET_PROJECT" && fail 'V7 containers using the target volumes are running'

# Compose is the source of truth for the images, so the user does not need to
# know where PostgreSQL binaries are stored inside either Docker image.
compose "$SOURCE_PROJECT" "$SOURCE_COMPOSE_FILE" config >/dev/null || fail 'V5 Compose configuration is invalid'
compose "$TARGET_PROJECT" "$TARGET_COMPOSE_FILE" config >/dev/null || fail 'V7 Compose configuration is invalid'
SOURCE_IMAGE=$(compose_service_image "$SOURCE_PROJECT" "$SOURCE_COMPOSE_FILE" postgresql)
TARGET_IMAGE=$(compose_service_image "$TARGET_PROJECT" "$TARGET_COMPOSE_FILE" postgresql)
[[ -n "$SOURCE_IMAGE" ]] || fail 'V5 Compose must use a PostgreSQL 12 image'
[[ -n "$TARGET_IMAGE" ]] || fail 'V7 Compose must use a PostgreSQL 16 image'

# Pull only missing images; an existing local image is reused unchanged.
docker image inspect "$SOURCE_IMAGE" >/dev/null 2>&1 || docker pull "$SOURCE_IMAGE"
docker image inspect "$TARGET_IMAGE" >/dev/null 2>&1 || docker pull "$TARGET_IMAGE"
SOURCE_VERSION=$(docker run --rm --network none --entrypoint postgres "$SOURCE_IMAGE" --version)
TARGET_VERSION=$(docker run --rm --network none --entrypoint postgres "$TARGET_IMAGE" --version)
SOURCE_MAJOR=$(awk '{print $NF}' <<< "$SOURCE_VERSION" | cut -d. -f1)
TARGET_MAJOR=$(awk '{print $NF}' <<< "$TARGET_VERSION" | cut -d. -f1)
[[ "$SOURCE_MAJOR" == 12 ]] || fail "source image is not PostgreSQL 12: $SOURCE_VERSION"
[[ "$TARGET_MAJOR" == 16 ]] || fail "target image is not PostgreSQL 16: $TARGET_VERSION"

TARGET_CONFIG=$(compose "$TARGET_PROJECT" "$TARGET_COMPOSE_FILE" config)
grep -Fq "$TARGET_VOLUMES/db" <<< "$TARGET_CONFIG" || fail 'V7 PostgreSQL must bind-mount the target volumes/db directory'
grep -Fq '/var/lib/postgresql/data' <<< "$TARGET_CONFIG" || fail 'V7 PostgreSQL bind mount must target /var/lib/postgresql/data'

SOURCE_DB_USER=$(dotenv_value "$SOURCE_PROJECT/.env" SQL_USER)
SOURCE_DB_NAME=$(dotenv_value "$SOURCE_PROJECT/.env" SQL_BASE)
SOURCE_DB_PASS=$(dotenv_value "$SOURCE_PROJECT/.env" SQL_PASS)
TARGET_DB_USER=$(dotenv_value "$TARGET_PROJECT/.env" SQL_USER)
TARGET_DB_NAME=$(dotenv_value "$TARGET_PROJECT/.env" SQL_BASE)
TARGET_DB_PASS=$(dotenv_value "$TARGET_PROJECT/.env" SQL_PASS)
[[ -n "$SOURCE_DB_USER" && -n "$SOURCE_DB_NAME" && -n "$SOURCE_DB_PASS" ]] || fail 'V5 .env must define SQL_USER, SQL_BASE, and SQL_PASS'
[[ "$SOURCE_DB_USER" == "$TARGET_DB_USER" && "$SOURCE_DB_NAME" == "$TARGET_DB_NAME" && "$SOURCE_DB_PASS" == "$TARGET_DB_PASS" ]] || \
  fail 'V7 SQL_USER, SQL_BASE, and SQL_PASS must match V5 because pg_upgrade preserves source roles and databases'

# pg_upgrade does not relocate external tablespaces. Refuse them instead of
# producing a cluster with broken pg_tblspc links.
if [[ -d "$SOURCE_DB/pg_tblspc" ]] && find "$SOURCE_DB/pg_tblspc" -mindepth 1 -maxdepth 1 -type l -print -quit | grep -q .; then
  fail 'external PostgreSQL tablespaces are not supported by this migration script'
fi

# Estimate bytes used and available; these checks prevent avoidable mid-run failures.
dir_size_bytes() { du -sB1 "$1" | awk '{print $1}'; }
available_bytes() { df -PB1 "$1" | awk 'NR == 2 {print $4}'; }
SOURCE_DB_SIZE=$(dir_size_bytes "$SOURCE_DB")
SOURCE_APP_SIZE=0
for source_path in \
  "$SOURCE_PROJECT/volumes/hmdm-config" \
  "$SOURCE_PROJECT/volumes/work" \
  "$SOURCE_PROJECT/volumes/letsencrypt"; do
  if [[ -e "$source_path" ]]; then
    SOURCE_APP_SIZE=$((SOURCE_APP_SIZE + $(dir_size_bytes "$source_path")))
  fi
done
WORK_PARENT=$(dirname "$WORK_DIR")
TARGET_PARENT=$(dirname "$TARGET_VOLUMES")
[[ -d "$WORK_PARENT" ]] || fail "workspace parent directory does not exist: $WORK_PARENT"
[[ -d "$TARGET_PARENT" ]] || fail "target parent directory does not exist: $TARGET_PARENT"
WORK_AVAILABLE=$(available_bytes "$WORK_PARENT")
TARGET_AVAILABLE=$(available_bytes "$TARGET_PARENT")
WORK_REQUIRED=$((SOURCE_DB_SIZE * 2 + SOURCE_DB_SIZE / 5))
TARGET_REQUIRED=$((SOURCE_DB_SIZE + SOURCE_APP_SIZE + SOURCE_DB_SIZE / 5))
(( WORK_AVAILABLE >= WORK_REQUIRED )) || fail "insufficient free space for workspace: need approximately $WORK_REQUIRED bytes, have $WORK_AVAILABLE"
(( TARGET_AVAILABLE >= TARGET_REQUIRED )) || fail "insufficient free space for V7 destination: need approximately $TARGET_REQUIRED bytes, have $TARGET_AVAILABLE"

# The target image supplies the runtime libraries and PostgreSQL 16 binaries.
# The PostgreSQL 12 /usr/local tree is copied into /opt/postgresql12 so both
# versions are available in one compatible Alpine-based migration image.
TARGET_UID=$(docker run --rm --network none --entrypoint id "$TARGET_IMAGE" -u postgres) || fail "could not determine postgres UID in target image: $TARGET_IMAGE"
TARGET_GID=$(docker run --rm --network none --entrypoint id "$TARGET_IMAGE" -g postgres) || fail "could not determine postgres GID in target image: $TARGET_IMAGE"
[[ "$TARGET_UID" =~ ^[0-9]+$ && "$TARGET_GID" =~ ^[0-9]+$ ]] || fail 'target PostgreSQL UID/GID is invalid'

if [[ "$CHECK_ONLY" != --check ]]; then
  [[ -t 0 ]] || fail 'run the migration in an interactive terminal'
  printf 'V5 project: %s\nV7 project: %s\n' "$SOURCE_PROJECT" "$TARGET_PROJECT"
  printf 'The script will stop V5, upgrade its database, install V7 data, start PostgreSQL V7, verify it, and start all V7 services.\n'
  printf 'V5 will remain stopped. A separate full-server backup must already exist.\n'
  read -r -p 'Backup is ready and I authorize the service switch. Type MIGRATE: ' CONFIRM
  [[ "$CONFIRM" == MIGRATE ]] || { printf 'Cancelled; no services were changed.\n'; exit 1; }
  compose "$SOURCE_PROJECT" "$SOURCE_COMPOSE_FILE" down
  project_is_running "$SOURCE_PROJECT" && fail 'V5 containers are still using source volumes after shutdown'
  source_db_in_use "$SOURCE_DB" && fail "a process is still using source database directory: $SOURCE_DB"
fi

mkdir -p "$WORK_DIR" "$TARGET_VOLUMES"
cleanup() {
  docker rm -f "$EXTRACT_CONTAINER" >/dev/null 2>&1 || true
  docker image rm "$MIGRATION_IMAGE" >/dev/null 2>&1 || true
  if [[ "$CHECK_ONLY" == --check ]]; then
    rm -rf "$WORK_DIR" "$MIGRATION_STAGE"
  else
    rm -rf "$BUILD_CONTEXT" "$SOCKET_DIR" "$MIGRATION_STAGE"
  fi
}
trap cleanup EXIT

mkdir -p "$BUILD_CONTEXT/postgresql12" "$BUILD_CONTEXT/icu"
docker create --name "$EXTRACT_CONTAINER" "$SOURCE_IMAGE" >/dev/null
docker cp "$EXTRACT_CONTAINER:/usr/local/." "$BUILD_CONTEXT/postgresql12/"
docker rm "$EXTRACT_CONTAINER" >/dev/null
docker run --rm --network none --entrypoint /bin/sh "$SOURCE_IMAGE" \
  -c 'find /usr/lib -maxdepth 1 -name "libicu*.so*" -print | sed "s#^/usr/lib/##" | tar -C /usr/lib -cf - -T -' | tar -C "$BUILD_CONTEXT/icu" -xf -
cat > "$BUILD_CONTEXT/Dockerfile" <<EOF
FROM $TARGET_IMAGE
COPY postgresql12/ /opt/postgresql12/
COPY icu/ /usr/lib/
EOF
docker build --tag "$MIGRATION_IMAGE" "$BUILD_CONTEXT" >/dev/null

# Make the host directories writable by the postgres user inside the migration image.
mkdir -p "$OLD_DB" "$NEW_DB" "$SOCKET_DIR"
chown -R "$TARGET_UID:$TARGET_GID" "$OLD_DB" "$NEW_DB" "$SOCKET_DIR"

# Run pg_controldata from the extracted PostgreSQL 12 installation.
control_value() {
  local key=$1
  docker_exec /opt/postgresql12/bin/pg_controldata /migration/old | \
    awk -F: -v key="$key" '$1 ~ "^[[:space:]]*" key "[[:space:]]*$" {sub(/^[^:]*:[[:space:]]*/, ""); sub(/[[:space:]]+$/, ""); print; exit}'
}

# Upgrade a private copy so pg_upgrade never operates on the V5 source cluster.
rsync -aHAX --numeric-ids "$SOURCE_DB/" "$OLD_DB/"
chown -R "$TARGET_UID:$TARGET_GID" "$OLD_DB"
SOURCE_CHECKSUM_VALUE=$(docker_old_exec /opt/postgresql12/bin/pg_controldata /migration/old | awk -F: '/Data page checksum version/ {gsub(/[[:space:]]/, "", $2); print $2; exit}')
[[ "$SOURCE_CHECKSUM_VALUE" == 0 || "$SOURCE_CHECKSUM_VALUE" == 1 ]] || fail 'could not determine source data-checksum setting'
SOURCE_METADATA=$(source_cluster_metadata "$SOURCE_DB_USER" "$SOURCE_DB_NAME")
IFS='|' read -r SOURCE_ENCODING SOURCE_COLLATE SOURCE_CTYPE <<< "$SOURCE_METADATA"
[[ -n "$SOURCE_ENCODING" && -n "$SOURCE_COLLATE" && -n "$SOURCE_CTYPE" ]] || fail 'could not determine source database encoding and locale settings'

printf 'V5 is stopped; upgrading the isolated database copy now.\n'

# Initialize a PostgreSQL 16 cluster with the source locale and checksum settings.
INITDB_ARGS=(--username="$SOURCE_DB_USER" --encoding="$SOURCE_ENCODING" --lc-collate="$SOURCE_COLLATE" --lc-ctype="$SOURCE_CTYPE")
[[ "$SOURCE_CHECKSUM_VALUE" == 1 ]] && INITDB_ARGS+=(--data-checksums)
docker_exec /usr/local/bin/initdb -D /migration/new "${INITDB_ARGS[@]}"

PG_UPGRADE=(
  /usr/local/bin/pg_upgrade
  --old-datadir=/migration/old
  --new-datadir=/migration/new
  --old-bindir=/opt/postgresql12/bin
  --new-bindir=/usr/local/bin
  --socketdir=/migration/socket
  --old-port=55432
  --new-port=55433
  --username="$SOURCE_DB_USER"
  --old-options=-c\ config_file=/migration/old/postgresql.conf
  --new-options=-c\ config_file=/migration/new/postgresql.conf
)

docker_exec "${PG_UPGRADE[@]}" --check
if [[ "$CHECK_ONLY" == --check ]]; then
  printf 'pg_upgrade preflight check completed; temporary workspace removed.\n'
  exit 0
fi

docker_exec "${PG_UPGRADE[@]}"

# Validate the upgraded cluster over a private Unix socket without exposing TCP.
UPGRADED_VERSION=$(docker_shell '\
  set -eu
  /usr/local/bin/pg_ctl -D /migration/new -o "-c listen_addresses= -c unix_socket_directories=/migration/socket -c port=55433" -w start >/dev/null 2>&1
  trap "/usr/local/bin/pg_ctl -D /migration/new -m fast -w stop >/dev/null 2>&1" EXIT
  /usr/local/bin/psql -X -A -t -h /migration/socket -p 55433 \
    -U "$1" -d "$2" -c "SHOW server_version_num"
' "$SOURCE_DB_USER" "$SOURCE_DB_NAME" | tr -d '[:space:]')
[[ "$UPGRADED_VERSION" =~ ^16[0-9]{4}$ ]] || fail "upgraded cluster is not PostgreSQL 16: server_version_num=$UPGRADED_VERSION"
docker_shell '\
  set -eu
  /usr/local/bin/pg_ctl -D /migration/new -o "-c listen_addresses= -c unix_socket_directories=/migration/socket -c port=55433" -w start >/dev/null 2>&1
  trap "/usr/local/bin/pg_ctl -D /migration/new -m fast -w stop >/dev/null 2>&1" EXIT
  /usr/local/bin/psql -X -v ON_ERROR_STOP=1 -h /migration/socket -p 55433 \
    -U "$1" -d "$2" -c "SELECT 1" >/dev/null
  /usr/local/bin/psql -X -v ON_ERROR_STOP=1 -h /migration/socket -p 55433 \
    -U "$1" -d "$2" -c "SELECT datname FROM pg_database ORDER BY datname"
' "$SOURCE_DB_USER" "$SOURCE_DB_NAME"

# Stage all target content before installation so failed copies leave V7 untouched.
install -d -m 700 "$MIGRATION_STAGE/volumes"
rsync -aHAX --numeric-ids "$NEW_DB/" "$MIGRATION_STAGE/volumes/db/"
PG_HBA="$MIGRATION_STAGE/volumes/db/pg_hba.conf"
if ! grep -Eq '^[[:space:]]*host[[:space:]]+all[[:space:]]+all[[:space:]]+samenet([[:space:]]|$)' "$PG_HBA"; then
  sed -i '1i# Allow HMDM to connect from the Compose network.\nhost    all    all    samenet    md5' "$PG_HBA"
fi
chown -R "$TARGET_UID:$TARGET_GID" "$MIGRATION_STAGE/volumes/db"

install -d "$MIGRATION_STAGE/volumes/hmdm-config" "$MIGRATION_STAGE/volumes/work" "$MIGRATION_STAGE/volumes/letsencrypt"
cp -a "$SOURCE_PROJECT/volumes/hmdm-config/ROOT.xml" "$MIGRATION_STAGE/volumes/hmdm-config/ROOT.xml"
mkdir -p "$MIGRATION_STAGE/volumes/work/files"
rsync -aHAX --stats -- "$SOURCE_PROJECT/volumes/work/files/" "$MIGRATION_STAGE/volumes/work/files/"

for directory in plugins emails; do
  if [[ -d "$SOURCE_PROJECT/volumes/work/$directory" ]]; then
    mkdir -p "$MIGRATION_STAGE/volumes/work/$directory"
    rsync -aHAX --stats -- "$SOURCE_PROJECT/volumes/work/$directory/" "$MIGRATION_STAGE/volumes/work/$directory/"
  fi
done

if [[ -d "$SOURCE_PROJECT/volumes/letsencrypt" ]]; then
  rsync -aHAX --stats -- "$SOURCE_PROJECT/volumes/letsencrypt/" "$MIGRATION_STAGE/volumes/letsencrypt/"
fi

# Install only into absent target paths after all conversion and copy steps pass.
mv "$MIGRATION_STAGE/volumes/db" "$TARGET_DB"
for directory in hmdm-config work letsencrypt; do
  mv "$MIGRATION_STAGE/volumes/$directory" "$TARGET_VOLUMES/$directory"
done

printf 'PostgreSQL 12 cluster upgraded to PostgreSQL 16.\n'
printf 'V7 database directory: %s\n' "$TARGET_DB"
printf 'V7 application data staged from V5; V7 .env was retained.\n'
printf 'Starting PostgreSQL V7 for readiness checks...\n'
compose "$TARGET_PROJECT" "$TARGET_COMPOSE_FILE" up -d postgresql
TARGET_READY=false
for attempt in $(seq 1 60); do
  if compose "$TARGET_PROJECT" "$TARGET_COMPOSE_FILE" exec -T postgresql pg_isready -U "$TARGET_DB_USER" -d "$TARGET_DB_NAME" >/dev/null 2>&1; then
    TARGET_READY=true
    break
  fi
  sleep 2
done
[[ "$TARGET_READY" == true ]] || fail 'PostgreSQL V7 did not become ready; V5 remains stopped and V7 PostgreSQL was left running for diagnostics'
TARGET_MAJOR=$(compose "$TARGET_PROJECT" "$TARGET_COMPOSE_FILE" exec -T postgresql postgres --version | awk '{print $3}' | cut -d. -f1)
[[ "$TARGET_MAJOR" == 16 ]] || fail "V7 PostgreSQL major version is not 16: $TARGET_MAJOR"
compose "$TARGET_PROJECT" "$TARGET_COMPOSE_FILE" exec -T postgresql psql -X -v ON_ERROR_STOP=1 -U "$TARGET_DB_USER" -d "$TARGET_DB_NAME" -c 'SELECT 1' >/dev/null
printf 'PostgreSQL 16 is ready. Starting the complete V7 stack...\n'
compose "$TARGET_PROJECT" "$TARGET_COMPOSE_FILE" up -d
HMDM_CONTAINER=$(compose "$TARGET_PROJECT" "$TARGET_COMPOSE_FILE" ps -q hmdm)
[[ -n "$HMDM_CONTAINER" ]] || fail 'V7 hmdm container was not created'

docker exec "$HMDM_CONTAINER" sh -lc '
  test "$LANG" = "C.UTF-8"
  test "$LC_ALL" = "C.UTF-8"
  java -XshowSettings:properties -version 2>&1 |
    grep -q "native.encoding = UTF-8"
' || fail 'V7 hmdm container is not configured for UTF-8'

if [[ "$TARGET_CERT_MODE" != http ]]; then
  HTTPS_READY=false
  for attempt in $(seq 1 60); do
    if docker exec "$HMDM_CONTAINER" sh -lc \
      'printf "" | openssl s_client -connect 127.0.0.1:8443 -servername "$BASE_DOMAIN" 2>/dev/null | openssl x509 -noout -subject >/dev/null 2>&1'; then
      HTTPS_READY=true
      break
    fi
    sleep 2
  done
  [[ "$HTTPS_READY" == true ]] || fail 'V7 HTTPS is not available; hmdm container was left running for diagnostics'
fi

printf 'Migration complete: HMDM V7 is running. V5 remains stopped.\n'
printf 'V7 project: %s\nWorkspace retained: %s\n' "$TARGET_PROJECT" "$WORK_DIR"
