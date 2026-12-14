# HMDM V7 — Kubernetes deployment

Kubernetes manifests for the HMDM V7 image, derived from `CONTAINER_CONTRACT.md`.
These manifests deploy **one** HMDM replica against an **externally managed**
PostgreSQL database. PostgreSQL, certificate issuance, storage classes and
external routing are operator responsibilities and are not created here.

> These manifests run the image as non-root (`runAsNonRoot: true`, UID/GID 999)
> under Pod Security Standard `restricted`. The entrypoint is dual-mode: it runs
> as root in Docker Compose and as the non-root `tomcat` user in Kubernetes.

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
│   ├── https-ingress-tls/      # TLS terminated at the Ingress (cert-manager)
│   └── k3s/                    # k3s: Traefik + cert-manager + MQTT via servicelb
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

`base/deployment.yaml` uses the dev tag `freepoint360/hmdm:7.06.1.14-ubuntu24-tomcat11`
(matching `.env.example`). For production, set the public image, for example:

```bash
cd kubernetes/base && kustomize edit set image freepoint360/hmdm=headwindmdm/hmdm:<tag>
```

or edit the `images:` block in `base/kustomization.yaml`.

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

## TLS modes

- **HTTP** (`base`, `overlays/http`): `PROTOCOL=http`, port 8080, no TLS.
- **HTTPS at the Ingress** (`overlays/https-ingress-tls`): cert-manager issues a
  certificate for the Ingress host; the pod keeps `PROTOCOL=http` and serves
  plain HTTP on 8080.

`PROTOCOL` controls TLS **inside** the container. The public URL scheme that the
server reports to devices (`base.url` in `ROOT.xml`, initial APK URLs in
`init.sql`) is controlled separately by `PUBLIC_PROTOCOL`, which defaults to
`PROTOCOL`. When TLS is terminated at the Ingress, keep `PROTOCOL=http` and set
`PUBLIC_PROTOCOL=https` (the `https-ingress-tls` overlay does this), so devices
receive `https://` URLs while the pod serves plain HTTP internally.

## MQTT

The MQTT endpoint (TCP `31000`) is on the `Service` but is **not** routable
through an HTTP Ingress. The `overlays/k3s` overlay adds a `hmdm-mqtt` Service of
type `LoadBalancer` (servicelb) for this; on other clusters add the equivalent
`NodePort`/`LoadBalancer` Service yourself.

## k3s

For a k3s cluster, apply the k3s overlay:

```bash
kubectl apply -k kubernetes/overlays/k3s
```

This overlay:

- sets `ingressClassName: traefik` (k3s default ingress controller);
- uses cert-manager (prerequisite: install cert-manager and a `ClusterIssuer`,
  e.g. `letsencrypt-prod`) to terminate TLS at the Ingress;
- adds a `hmdm-mqtt` `LoadBalancer` Service (servicelb/klipper) so devices can
  reach MQTT on `31000` — ensure port 31000 is free on the node;
- sets `PROXY_ADDRESSES` to the default k3s pod CIDR `10.42.0.0/16` so HMDM
  trusts `X-Forwarded-For` from Traefik (narrow or extend it if your pod CIDR
  differs; check Traefik access logs for the real source address).

For air-gapped installs, import the image with `k3s ctr images import`.

## Probes

| Probe | Type | Details | Window |
| --- | --- | --- | --- |
| startup | `tcpSocket :8080` | `periodSeconds: 10`, `failureThreshold: 30` | ~5 min for WAR + DB + APK init |
| readiness | `httpGet / :8080` | `periodSeconds: 15`, `failureThreshold: 3` | — |
| liveness | `httpGet / :8080` | `periodSeconds: 60`, `failureThreshold: 3` | — |

Port 8080 is always opened by Tomcat (the HTTPS connector is only defined when
`PROTOCOL=https`), so these probes work in both modes. Increase the startup
`failureThreshold` if WAR/APK downloads routinely exceed ~5 minutes.

## Constraints

- Exactly **one** replica. Horizontal scaling needs a separate design review
  (shared files/plugins, MQTT sessions, DB migrations) — see
  `CONTAINER_CONTRACT.md`.
- The Pod runs as non-root (`runAsNonRoot: true`, UID/GID 999) under Pod
  Security Standard `restricted`; a read-only root filesystem and a `USER tomcat`
  directive in the Dockerfile remain future hardening work.
- PostgreSQL is external and must be reachable at `SQL_HOST:SQL_PORT`; keep it
  private (do not expose port 5432).
