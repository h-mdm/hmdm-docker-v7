# Try HMDM V7 on k3s

This guide is for a first-time, single-node k3s test deployment of the HMDM
Community edition. The project has been runtime-tested on single-node k3s only;
other Kubernetes distributions and storage or ingress implementations are not
validated.

This setup has no automatic backup. Do not use it for valuable data unless you
have arranged backups outside this server.

## What you need

- A Linux server with at least 2 CPUs, 4 GB RAM, and 30 GB of free disk space.
- A public IP address and a DNS name pointing to that address.
- Inbound TCP ports 80, 443, and 31000 allowed by the server firewall and hosting provider.
- k3s installed with its default Traefik ingress, `servicelb`, and `local-path` storage.
- Helm, for installing cert-manager.
- This project checked out on the server.

The example below uses `mdm.example.com`. Replace it with your own DNS name.

## 1. Install k3s

On a clean server, install k3s using its standard installation command:

```bash
curl -sfL https://get.k3s.io | sh -
```

Check that the node is ready:

```bash
sudo k3s kubectl get nodes
```

There should be one node with status `Ready`. Check that Traefik is running:

```bash
sudo k3s kubectl get pods -A
```

The installer script needs a working `kubectl` command and access to the test
cluster. Verify this before continuing:

```bash
kubectl get nodes
```

If `kubectl` is not configured, use the k3s kubeconfig at
`/etc/rancher/k3s/k3s.yaml` to configure it for your administrator account.

## 2. Point your domain to the server

Create an `A` record with your DNS provider:

```text
mdm.example.com  A  YOUR_SERVER_PUBLIC_IP
```

Wait until the name resolves to the server's public IP. Let's Encrypt must be
able to reach the server on port 80 to issue the certificate.

## 3. Get the project and set your values

On the server, change to the project directory:

```bash
cd /opt/hmdm-docker-v7
```

Replace `hmdm7.free2www.win` with your domain in all three files:

- `kubernetes/base/configmap.yaml` (`BASE_DOMAIN`)
- `kubernetes/base/ingress.yaml` (Ingress host)
- `kubernetes/overlays/https-ingress-tls/ingress-patch.yaml` (TLS host)

Keep `PROTOCOL: "http"` in the ConfigMap. Traefik provides public HTTPS.

Choose a PostgreSQL password and put the same value in both places:

- `kubernetes/base/secret.yaml` (`SQL_PASS`)
- `kubernetes/postgres.yaml` (`POSTGRES_PASSWORD`)

Do not leave the sample password in place. Do not commit or share files containing
your real password.

Check that the image in `kubernetes/base/deployment.yaml` is available to your
server. The current manifest uses a development image; change it to an image
and tag you are authorized to use if needed.

## 4. Install cert-manager

Install Helm if it is not already available. Then install cert-manager:

```bash
helm repo add jetstack https://charts.jetstack.io
helm repo update
helm upgrade --install cert-manager jetstack/cert-manager \
  --namespace cert-manager \
  --create-namespace \
  --set crds.enabled=true
```

Wait until cert-manager's pods are running:

```bash
kubectl get pods -n cert-manager
```

## 5. Create the Let's Encrypt issuer

Create a file named `/tmp/letsencrypt-prod.yaml` with the following content.
Replace `admin@example.com` with an email address you can access:

```yaml
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: letsencrypt-prod
spec:
  acme:
    email: admin@example.com
    server: https://acme-v02.api.letsencrypt.org/directory
    privateKeySecretRef:
      name: letsencrypt-prod
    solvers:
      - http01:
          ingress:
            ingressClassName: traefik
```

Apply the issuer and check it:

```bash
kubectl apply -f /tmp/letsencrypt-prod.yaml
kubectl wait --for=condition=Ready clusterissuer/letsencrypt-prod --timeout=2m
```

## 6. Run the installer

From the project directory, run:

```bash
bash k3s/install-k3s.sh
```

The script displays the Kubernetes context and asks you to confirm before it
applies anything. Confirm that this is your test k3s cluster.

The script applies the namespace and PostgreSQL, waits for PostgreSQL, applies
the HMDM k3s overlay, and waits for HMDM to become ready. It does not install
software, edit configuration files, delete resources, or reset data.

## 7. Open HMDM and check MQTT

When the installer reports that HMDM is ready, open:

```text
https://YOUR_DOMAIN/
```

For example, `https://mdm.example.com/`.

The k3s overlay also exposes MQTT on TCP port 31000. Ensure that this port is
allowed by the server firewall and hosting provider for enrolled devices.
The `hmdm-mqtt` Service uses k3s servicelb (klipper), which binds port 31000
directly on the node via hostPort; the port must also be free (not used by
another process), not just allowed by the firewall.

Useful status commands:

```bash
kubectl get pods -n hmdm
kubectl get pvc -n hmdm
kubectl get ingress -n hmdm
kubectl get certificate -n hmdm
kubectl get svc -n hmdm
```

If HMDM does not become ready, inspect its logs:

```bash
kubectl logs -n hmdm deployment/hmdm
```

## Updating the HMDM panel

The HMDM panel can be updated from the administration interface.

1. Sign in to HMDM.
2. Open the panel update section.
3. Click **Get update** or **Update**.
4. Wait until the update has finished downloading completely.
5. Restart the HMDM Deployment:

   ```bash
   kubectl rollout restart deployment/hmdm -n hmdm
   ```

6. Wait until the new Pod is ready:

   ```bash
   kubectl rollout status deployment/hmdm \
     -n hmdm \
     --timeout=20m
   ```

The downloaded update is stored in the persistent HMDM files volume:

```text
/usr/local/tomcat/work/files
```

At startup, the container detects the update manifest, installs the downloaded
WAR, and starts HMDM with the new panel version. The `hmdm-data` PVC is not
deleted when the Deployment is restarted.

After the restart:

```bash
kubectl get pods -n hmdm
kubectl logs -n hmdm deployment/hmdm
```

Open the **About** section in HMDM and verify that the panel version has changed.

Do not run `kubectl delete pvc`, change `HMDM_URL`, or set
`FORCE_RECONFIGURE=true` for a normal panel update. `FORCE_RECONFIGURE` can
regenerate configuration and overwrite customized email templates.

## Data and backups

PostgreSQL uses k3s `local-path` storage. HMDM files, plugins, and email
templates use a PVC backed by the cluster's default StorageClass. A normal
server reboot should preserve data while the disk and k3s storage directories
remain intact.

There is no automatic backup or restore job. Disk failure, loss or
reinstallation of the server, deleting a PVC, or removing k3s storage can
permanently destroy data. Back up PostgreSQL and the HMDM data PVC to a
different machine or storage system before using this setup for anything
important. A pod restart is not a backup.
