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

# Show the active cluster context so the operator can avoid applying to the wrong cluster.
if ! context="$("${KUBECTL[@]}" config current-context 2>/dev/null)"; then
    printf 'ERROR: Cannot read the current Kubernetes context. Configure kubectl first.\n' >&2
    exit 1
fi
printf 'Current Kubernetes context: %s\n' "${context}"
printf 'This installer will create or update resources in namespace hmdm.\n'
read -r -p 'Continue only if this is your test k3s cluster [y/N]: ' answer
if [[ ! "${answer}" =~ ^[Yy]$ ]]; then
    printf 'Cancelled; no Kubernetes resources were changed.\n'
    exit 0
fi

# Verify that the cluster has a ready node before applying any resources.
if ! "${KUBECTL[@]}" wait --for=condition=Ready nodes --all --timeout=60s; then
    printf 'ERROR: No ready Kubernetes node was confirmed.\n' >&2
    exit 1
fi

# Verify that cert-manager and the production ClusterIssuer are ready for HTTPS.
if ! "${KUBECTL[@]}" wait --for=condition=Available deployment/cert-manager \
    --namespace cert-manager --timeout=120s; then
    printf 'ERROR: cert-manager is not available in namespace cert-manager.\n' >&2
    exit 1
fi
if ! "${KUBECTL[@]}" wait --for=condition=Ready clusterissuer/letsencrypt-prod \
    --timeout=120s; then
    printf 'ERROR: ClusterIssuer letsencrypt-prod is not Ready.\n' >&2
    exit 1
fi

# Create the application namespace before applying the PostgreSQL resources.
"${KUBECTL[@]}" apply -f "${PROJECT_DIR}/kubernetes/base/namespace.yaml"

# Apply PostgreSQL without deleting or resetting its StatefulSet or persistent volume.
"${KUBECTL[@]}" apply -f "${PROJECT_DIR}/kubernetes/postgres.yaml"

# Wait for the PostgreSQL StatefulSet before starting HMDM.
"${KUBECTL[@]}" rollout status statefulset/postgresql \
    --namespace hmdm --timeout=5m

# Apply the tested k3s overlay, including HMDM, ingress, TLS, storage, and MQTT service.
"${KUBECTL[@]}" apply -k "${PROJECT_DIR}/kubernetes/overlays/k3s"

# Wait for HMDM's startup probe and rollout to report the application ready.
"${KUBECTL[@]}" rollout status deployment/hmdm \
    --namespace hmdm --timeout=15m

# Print the next commands for checking the installed resources and application logs.
printf '\nHMDM is ready. Check the resources with:\n'
printf '  %q get pods,pvc,svc,ingress,certificate -n hmdm\n' "${KUBECTL[0]}"
printf 'If the website is not reachable, inspect logs with:\n'
printf '  %q logs -n hmdm deployment/hmdm\n' "${KUBECTL[0]}"
