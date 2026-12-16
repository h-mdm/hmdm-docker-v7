#!/usr/bin/env bash
set -Eeuo pipefail

# Resolve the project directory so this script works from any current directory.
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

# Prefer kubectl; use the k3s kubectl wrapper when kubectl is not installed.
if command -v kubectl >/dev/null 2>&1; then
    KUBECTL=(kubectl)
elif command -v k3s >/dev/null 2>&1; then
    KUBECTL=(k3s kubectl)
else
    printf 'ERROR: Install k3s or kubectl and configure access to your test cluster.\n' >&2
    exit 1
fi

# Confirm that all manifests required by this installation are present.
required_files=(
    "kubernetes/base/namespace.yaml"
    "kubernetes/postgres.yaml"
    "kubernetes/overlays/k3s/kustomization.yaml"
)
for file in "${required_files[@]}"; do
    if [[ ! -f "${PROJECT_DIR}/${file}" ]]; then
        printf 'ERROR: Required project file not found: %s\n' "${file}" >&2
        exit 1
    fi
done

# Pre-flight checks on values that must agree between files. These are local
# checks and run before any cluster interaction.
SQL_PASS_VALUE="$(sed -n 's/^[[:space:]]*SQL_PASS:[[:space:]]*//p' "${PROJECT_DIR}/kubernetes/base/secret.yaml")"
PG_PASSWORD_VALUE="$(sed -n '/name: POSTGRES_PASSWORD/{n;s/^[[:space:]]*value:[[:space:]]*//p;}' "${PROJECT_DIR}/kubernetes/postgres.yaml")"
if [[ -n "${SQL_PASS_VALUE}" && -n "${PG_PASSWORD_VALUE}" && "${SQL_PASS_VALUE}" != "${PG_PASSWORD_VALUE}" ]]; then
    printf 'ERROR: SQL_PASS (base/secret.yaml) and POSTGRES_PASSWORD (postgres.yaml) differ; HMDM could not log in to PostgreSQL.\n' >&2
    exit 1
fi
if [[ "${SQL_PASS_VALUE}" == "change-me-to-a-strong-random-password" ]]; then
    printf 'WARNING: PostgreSQL password is still the placeholder value in base/secret.yaml and postgres.yaml.\n' >&2
    printf '         Set a strong random password in both files before using this for anything important.\n' >&2
fi

BASE_DOMAIN_VALUE="$(sed -n 's/^[[:space:]]*BASE_DOMAIN:[[:space:]]*//p' "${PROJECT_DIR}/kubernetes/base/configmap.yaml" | tr -d '"')"
INGRESS_HOST_VALUE="$(sed -n 's/^[[:space:]]*-[[:space:]]*host:[[:space:]]*//p' "${PROJECT_DIR}/kubernetes/base/ingress.yaml")"
if [[ -n "${BASE_DOMAIN_VALUE}" && -n "${INGRESS_HOST_VALUE}" && "${BASE_DOMAIN_VALUE}" != "${INGRESS_HOST_VALUE}" ]]; then
    printf 'WARNING: BASE_DOMAIN (%s) differs from the Ingress host (%s).\n' "${BASE_DOMAIN_VALUE}" "${INGRESS_HOST_VALUE}" >&2
    printf '         Update base/configmap.yaml, base/ingress.yaml and overlays/https-ingress-tls/ingress-patch.yaml so they match.\n' >&2
fi

# Show the active cluster context so the operator can avoid applying to the wrong cluster.
if ! context="$("${KUBECTL[@]}" config current-context 2>/dev/null)"; then
    printf 'ERROR: Cannot read the current Kubernetes context. Configure kubectl first.\n' >&2
    exit 1
fi
printf 'Current Kubernetes context: %s\n' "${context}"
printf 'This installer will create or update resources in namespace hmdm.\n'
answer=""
# `|| true` keeps a non-interactive run (stdin closed, e.g. from a pipeline or
# CI) from aborting the whole script under `set -e`; an empty answer is treated
# as "no" below.
read -r -p 'Continue only if this is your test k3s cluster [y/N]: ' answer || true
if [[ ! "${answer}" =~ ^[Yy]$ ]]; then
    printf 'Cancelled; no Kubernetes resources were changed.\n'
    exit 0
fi

# Verify that the cluster has a ready node before applying any resources.
if ! "${KUBECTL[@]}" wait --for=condition=Ready nodes --all --timeout=60s; then
    printf 'ERROR: No ready Kubernetes node was confirmed.\n' >&2
    exit 1
fi

# The PostgreSQL PVC pins StorageClass local-path (the k3s default). Fail early
# with a clear message instead of leaving the PVC Pending if the class is gone.
if ! "${KUBECTL[@]}" get storageclass local-path >/dev/null 2>&1; then
    printf 'ERROR: StorageClass "local-path" was not found; kubernetes/postgres.yaml depends on it.\n' >&2
    exit 1
fi

# Verify that cert-manager (including its webhook) and the production
# ClusterIssuer are ready for HTTPS. The webhook must be up for the later
# Ingress/Certificate resources to be accepted.
for deployment in cert-manager cert-manager-webhook; do
    if ! "${KUBECTL[@]}" wait --for=condition=Available "deployment/${deployment}" \
        --namespace cert-manager --timeout=120s; then
        printf 'ERROR: %s is not available in namespace cert-manager.\n' "${deployment}" >&2
        exit 1
    fi
done
if ! "${KUBECTL[@]}" wait --for=condition=Ready clusterissuer/letsencrypt-prod \
    --timeout=120s; then
    printf 'ERROR: ClusterIssuer letsencrypt-prod is not Ready.\n' >&2
    exit 1
fi

# Create the application namespace before applying the PostgreSQL resources.
"${KUBECTL[@]}" apply -f "${PROJECT_DIR}/kubernetes/base/namespace.yaml"

# Apply PostgreSQL without deleting or resetting its StatefulSet or persistent volume.
"${KUBECTL[@]}" apply -f "${PROJECT_DIR}/kubernetes/postgres.yaml"

# Wait for the PostgreSQL StatefulSet to become Ready (the pod's pg_isready
# readiness probe must pass, so the database accepts connections) before HMDM.
"${KUBECTL[@]}" rollout status statefulset/postgresql \
    --namespace hmdm --timeout=5m

# Apply the tested k3s overlay, including HMDM, ingress, TLS, storage, and MQTT service.
"${KUBECTL[@]}" apply -k "${PROJECT_DIR}/kubernetes/overlays/k3s"

# Wait for HMDM's startup probe and rollout to report the application ready.
# The first run downloads the WAR, runs database migrations and regenerates APK
# files, so allow extra time beyond the ~5-minute startup-probe window.
"${KUBECTL[@]}" rollout status deployment/hmdm \
    --namespace hmdm --timeout=20m

# Print the next commands for checking the installed resources and application logs.
printf '\nHMDM is ready. Check the resources with:\n'
printf '  %q get pods,pvc,svc,ingress,certificate -n hmdm\n' "${KUBECTL[0]}"
printf 'If the website is not reachable, inspect logs with:\n'
printf '  %q logs -n hmdm deployment/hmdm\n' "${KUBECTL[0]}"
