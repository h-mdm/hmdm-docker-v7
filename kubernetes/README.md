# HMDM V7 — Kubernetes deployment

Kubernetes manifests for the HMDM V7 image, derived from `CONTAINER_CONTRACT.md`.
These manifests deploy **one** HMDM replica against an **externally managed**
PostgreSQL database. PostgreSQL, certificate issuance, storage classes and
external routing are operator responsibilities and are not created here.

> These manifests target the image *after* Phase 1 hardening
> (`healthcheck.sh`, bounded startup waits, escaped template substitution). They
> still expect the entrypoint to run as **root** — `runAsNonRoot` is Phase 3.

## Prerequisites

- A Kubernetes cluster with a default `StorageClass` (or set one in
  `base/pvc-files.yaml`).
- An Ingress controller (for HTTP/HTTPS routing).
- `cert-manager` and a `ClusterIssuer` (only for the `https-ingress-tls`
  overlay).
- A PostgreSQL 16 (or compatible) instance reachable from the cluster. The
  manifests do not deploy PostgreSQL.

## Layout

```
kubernetes/
├── kustomization.yaml          # entry point → base (plain HTTP)
├── base/                       # Namespace, Secret, ConfigMap, PVC, Deployment,
│                               # Service, Ingress
├── overlays/
│   ├── http/                   # PROTOCOL=http (explicit variant)
│   └── https-ingress-tls/      # TLS terminated at the Ingress (cert-manager)
└── README.md
```

## Configuration

| Where | What |
| --- | --- |
| `base/secret.yaml` | `SQL_PASS`, `SHARED_SECRET`, `KEYSTORE_PASSWORD`, `SMTP_PASSWORD` |
| `base/configmap.yaml` | `HMDM_URL`, `BASE_DOMAIN`, PostgreSQL connection, `PROTOCOL`, SMTP, MQTT, proxy, timeouts, etc. |
| `base/deployment.yaml` | Image, probes, security context, volumes, resources |

The ConfigMap sets `K8S_MODE: "true"`, which makes the entrypoint expect the
split PVC layout (separate mounts on `work/files` and `work/plugins`), skip the
`/etc/hosts` update, and fail fast if a data directory is missing or read-only.

The `Secret` contains **placeholders** — replace them with real values through
your secret management tool (SealedSecrets, External Secrets, SOPS, Vault) and
never commit real secrets. `SHARED_SECRET` is a shared protocol constant: use
the public community preset (`changeme-C3z9vi54`) for the open-source edition or
the vendor-provided value for the Premium edition.

The Deployment injects the ConfigMap via `envFrom` and each secret via
`valueFrom.secretKeyRef`.

### Image

`base/deployment.yaml` uses the dev tag `freepoint360/hmdm:7.05.2.10-ubuntu24-tomcat11`
(matching `.env.example`). For production, set the public image, for example:

```bash
cd kubernetes/base && kustomize edit set image hmdm=headwindmdm/hmdm:7.05.2
```

or edit the `image:` field directly.

## Storage layout

| Path | Backing | Persistence |
| --- | --- | --- |
| `/usr/local/tomcat/work/files` | PVC `hmdm-data` (subPath `files`) | Durable (APKs, web updates) |
| `/usr/local/tomcat/work/plugins` | PVC `hmdm-data` (subPath `plugins`) | Durable |
| `/usr/local/tomcat/work/emails` | PVC `hmdm-data` (subPath `emails`) | Durable (custom email templates) |
| `/usr/local/tomcat/work/cache` | `emptyDir` | Ephemeral (downloaded WAR) |
| `/usr/local/tomcat/work/logs` | `emptyDir` | Ephemeral |
| `/usr/local/tomcat/work/init.sql`, `log4j-hmdm.xml` | container layer | Regenerated each start |
| `/usr/local/tomcat/conf/Catalina/localhost/ROOT.xml` | container layer | Regenerated each start |
| `/usr/local/tomcat/webapps`, `conf/server.xml`, `ssl/hmdm.p12` | container layer | Regenerated each start |

`webapps` is intentionally **not** persisted: each Pod installs a fresh WAR from
`HMDM_URL`, and web-panel updates are preserved through the manifest under
`work/files` (on the PVC) and re-applied at restart.

## Applying

Plain HTTP (no TLS):

```bash
kubectl apply -k kubernetes/
# or explicitly:
kubectl apply -k kubernetes/overlays/http
```

HTTPS terminated at the Ingress:

```bash
kubectl apply -k kubernetes/overlays/https-ingress-tls
```

Before applying, set `BASE_DOMAIN` (ConfigMap) and the Ingress host to your real
domain.

## TLS modes and a known limitation

- **HTTP** (`base`, `overlays/http`): `PROTOCOL=http`, port 8080, no TLS.
- **HTTPS at the Ingress** (`overlays/https-ingress-tls`): cert-manager issues a
  certificate for the Ingress host; the pod keeps `PROTOCOL=http` and serves
  plain HTTP on 8080.

The current image uses `PROTOCOL` for **both** in-container TLS and the public
URL scheme (`base.url` in `ROOT.xml`, initial APK URLs in `init.sql`). As a
result, when TLS is terminated at the Ingress the pod still generates `http://`
URLs for devices. Until the image decouples the public URL scheme from
in-container TLS, either:

- accept `http://` device URLs behind an Ingress HTTP→HTTPS redirect, or
- run TLS inside the container (`PROTOCOL=https`) and supply certificates via a
  Secret/CSI (not covered by these overlays).

## MQTT

The MQTT endpoint (TCP `31000`) is on the `Service` but is **not** routable
through an HTTP Ingress. To expose it to devices, add a `NodePort`/`LoadBalancer`
Service, for example:

```yaml
apiVersion: v1
kind: Service
metadata:
  name: hmdm-mqtt
  namespace: hmdm
spec:
  type: LoadBalancer
  selector:
    app.kubernetes.io/name: hmdm
  ports:
    - name: mqtt
      port: 31000
      targetPort: mqtt
      protocol: TCP
```

## Probes

| Probe | Type | Details | Window |
| --- | --- | --- | --- |
| startup | `tcpSocket :8080` | `periodSeconds: 10`, `failureThreshold: 30` | ~5 min for WAR + DB + APK init |
| readiness | `httpGet / :8080` | `periodSeconds: 15`, `failureThreshold: 3` | — |
| liveness | `httpGet / :8080` | `periodSeconds: 60`, `failureThreshold: 3` | — |

Port 8080 is always opened by Tomcat (both HTTP and HTTPS connectors are defined
in `server.xml`), so these probes work in both modes. Increase the startup
`failureThreshold` if WAR/APK downloads routinely exceed ~5 minutes.

## Constraints

- Exactly **one** replica. Horizontal scaling needs a separate design review
  (shared files/plugins, MQTT sessions, DB migrations) — see
  `CONTAINER_CONTRACT.md`.
- The entrypoint runs as root (chown, WAR install). `runAsNonRoot`, read-only
  root filesystem and `USER tomcat` are Phase 3 hardening and are not set here.
- PostgreSQL is external and must be reachable at `SQL_HOST:SQL_PORT`; keep it
  private (do not expose port 5432).
