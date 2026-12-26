# Kubernetes Homelab from Scratch: k3s + Cloudflare Tunnel + Vaultwarden-backed ESO

_As of 2026-10-26_

## Overview

You end with a single-node k3s cluster that opens **no inbound ports except SSH**: every public hostname reaches it through an outbound Cloudflare Tunnel, and every app secret is pulled from your Vaultwarden account on `vault.vaultwarden.uk` by External Secrets Operator (ESO).

```
                            ┌──────────────── kube-01 · k3s cluster ─────────────────┐
 Request path               │                                                        │
 ┌──────────┐  ┌──────────┐ │ ┌─────────────────┐  ┌────────────────┐  ┌───────────┐ │
 │ Browser  │─▶│Cloudflare│─┼▶│ cloudflared     │─▶│ Traefik        │─▶│ App pod   │ │
 │ HTTPS    │  │TLS + DNS │ │ │ outbound tunnel │  │ routes by Host │  │ Service + │ │
 └──────────┘  │*.example │ │ │ 2 replicas      │  │ ClusterIP only │  │ Ingress   │ │
               └──────────┘ │ └─────────────────┘  └────────────────┘  └─────▲─────┘ │
 Secret path                │                          writes a Secret,      │       │
 (synced every 10 min)      │                          the app mounts it     │       │
 ┌────────────────────────┐ │ ┌─────────────────┐                      ┌─────┴─────┐ │
 │ Vaultwarden (hosted)   │─┼▶│ bw serve        │─────────────────────▶│ ESO       │ │
 │ vault.vaultwarden.uk   │ │ │ unlocked vault  │                      │ webhook   │ │
 │ E2E-encrypted vault    │ │ │ ESO-only access │                      │ stores    │ │
 └────────────────────────┘ │ └─────────────────┘                      └───────────┘ │
                            └────────────────────────────────────────────────────────┘
```

The two trust boundaries are cloudflared (the only way in from the internet) and `bw serve` (the only way into the vault). Vaultwarden itself is the hosted instance at `vault.vaultwarden.uk`: nothing in the cluster serves it, and only `bw serve` talks to it, outbound over HTTPS.

| Component                  | Role                                                                                              | Namespace           |
| -------------------------- | ------------------------------------------------------------------------------------------------- | ------------------- |
| k3s                        | Kubernetes distribution; bundles Traefik, CoreDNS, local-path storage, a NetworkPolicy controller | kube-system         |
| cloudflared                | Outbound tunnel to Cloudflare's edge; forwards `*.example.com` to Traefik                         | cloudflared         |
| Traefik                    | Routes requests by `Host` header to Services via Ingress objects                                  | kube-system         |
| Vaultwarden (hosted)       | `vault.vaultwarden.uk`, a Bitwarden-compatible server; the source of truth for secrets            | outside the cluster |
| bitwarden-cli (`bw serve`) | Holds an unlocked vault and exposes it as a cluster-internal REST API                             | external-secrets    |
| External Secrets Operator  | Turns `ExternalSecret` objects into native Kubernetes `Secret`s                                   | external-secrets    |

**Why `bw serve` sits in the middle.** ESO's built-in Bitwarden provider targets Bitwarden _Secrets Manager_, a separate product Vaultwarden does not implement. Instead you run the Bitwarden CLI in `serve` mode and point ESO's generic **webhook** provider at it.

**Bootstrap order.** ESO can't fetch anything until it can log in to Vaultwarden, so exactly two secrets are created by hand. Everything after step 4 comes from Vaultwarden.

1. Server hardening and k3s.
2. cloudflared, using a tunnel token created by hand (manual secret 1).
3. A dedicated service account on `vault.vaultwarden.uk`, with an API key.
4. ESO and `bw serve`, with that account's API credentials created by hand (manual secret 2).
5. Every new app secret lives in Vaultwarden; optionally migrate secret 1 later.

## Prerequisites

You need one Linux server, a domain whose DNS is hosted on Cloudflare, and a workstation with `kubectl` and `helm`.

- **Server:** Ubuntu 24.04 LTS or Debian 12, at least 2 vCPU, 4 GB RAM, 40 GB disk. It only needs outbound internet; it can sit behind NAT.
- **Cloudflare:** the domain added to a Cloudflare account (nameservers switched), plus a Zero Trust organization (the free plan is enough).
- **Vaultwarden:** your account on `vault.vaultwarden.uk`, and the ability to create a second account there for the cluster (5.1).
- **Workstation:** `ssh`, `kubectl` and `helm` 3. No Docker or container registry: nothing in this guide builds an image.

**Placeholders used in every command below** — replace them with your own values.

| Placeholder   | Meaning                       | Example        |
| ------------- | ----------------------------- | -------------- |
| `example.com` | Your Cloudflare zone          | `gunther.dev`  |
| `SERVER_IP`   | Server's reachable IP for SSH | `203.0.113.10` |
| `admin`       | Your sudo user on the server  | `adrien`       |
| `kube-01`     | Server hostname               | `kube-01`      |

**Versions to pin.** Image tags below use `<..._VERSION>` placeholders instead of `latest`. Look up the current release once and write it in:

| Placeholder             | Where to find it                                                                                                                                       |
| ----------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `<CLOUDFLARED_VERSION>` | [cloudflared releases](https://github.com/cloudflare/cloudflared/releases)                                                                             |
| `<ESO_CHART_VERSION>`   | [External Secrets releases](https://github.com/external-secrets/external-secrets/releases) (needs ≥ 0.17 for the `external-secrets.io/v1` API)         |
| `<BW_CLI_VERSION>`      | [@bitwarden/cli on npm](https://www.npmjs.com/package/@bitwarden/cli), written in `package.json` (step 7.2)                                            |
| `node:22-alpine`        | Base image for the CLI pod; pin it as `node:22-alpine@sha256:...` with the digest from [Docker Hub](https://hub.docker.com/_/node/tags?name=22-alpine) |

Keep every manifest from this guide in a git repo (for example this `infra/` folder: shared components under `platform/<component>/`, per-app resources under `apps/<app>/`) so the cluster can be rebuilt. In this repo, `./bootstrap.sh` applies everything in order once k3s is up and the two manual secrets exist; see the [README](../README.md).

## 1. Prepare the server

Before installing anything, patch the OS, turn off password SSH, and set a firewall that allows only SSH in. Run these commands on the server.

**Already followed [00-server-from-scratch.md](00-server-from-scratch.md)?** Then skip the packages, user and SSH parts below, and **don't** run `ufw allow OpenSSH`: SSH stays on `tailscale0`. Keep only the two `10.42`/`10.43` ufw rules and the kernel limits. Everywhere this guide says `admin@SERVER_IP`, use `admin@kube-01` over the tailnet.

**Packages and basics**

```bash
sudo apt update && sudo apt full-upgrade -y
sudo apt install -y curl ca-certificates gnupg ufw fail2ban unattended-upgrades jq sqlite3
sudo hostnamectl set-hostname kube-01
sudo timedatectl set-timezone Europe/Zurich
sudo dpkg-reconfigure -plow unattended-upgrades   # answer Yes
```

**User, sudo and SSH hardening** are covered only in [00-server-from-scratch.md](00-server-from-scratch.md), steps 2 and 3. That guide includes a check that `admin` can log in with its key and use sudo before SSH is locked down, plus an automatic rollback if the new SSH config locks you out. Do them there, not here.

**Firewall.** Nothing needs to reach the server except SSH: web traffic comes in through the tunnel, and you reach the Kubernetes API over the tailnet (ufw allows 6443 only on `tailscale0`). The two `10.42`/`10.43` rules are k3s's default pod and service ranges, so in-cluster traffic is not blocked.

```bash
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw allow OpenSSH
sudo ufw allow from 10.42.0.0/16 to any
sudo ufw allow from 10.43.0.0/16 to any
sudo ufw enable
sudo ufw status verbose
```

**Kernel limits.** Many controllers run file watchers, so raise the inotify limits:

```bash
cat <<'EOF' | sudo tee /etc/sysctl.d/90-k8s.conf
fs.inotify.max_user_instances = 512
fs.inotify.max_user_watches = 524288
EOF
sudo sysctl --system
```

## 2. Install k3s

k3s installs a full single-node Kubernetes with one command. Before running it, write a config file that disables ServiceLB, the built-in load balancer that would bind ports 80/443 on the host. You don't need it: traffic arrives through the tunnel, not those ports.

**Config** — `/etc/rancher/k3s/config.yaml` on the server:

```yaml
write-kubeconfig-mode: "0600"
tls-san:
  - kube-01
  - kube-01.<tailnet>.ts.net # kubectl reaches the API over Tailscale by this name
  - 127.0.0.1
disable:
  - servicelb
secrets-encryption: true # encrypt Secrets at rest in the datastore
```

**Install**

```bash
curl -sfL https://get.k3s.io | INSTALL_K3S_CHANNEL=stable sh -
sudo k3s kubectl get nodes          # STATUS should be Ready within ~30 s
sudo k3s kubectl get pods -A        # coredns, traefik, local-path, metrics-server Running
```

**kubectl from your workstation.** Copy the kubeconfig and point it at the server's tailnet name. Port 6443 is open only on the tailnet, to whoever the policy grants `tcp:6443` on `tag:server`; no SSH session is needed.

```bash
# on the workstation
mkdir -p ~/.kube
ssh kube-01 'sudo cat /etc/rancher/k3s/k3s.yaml' > ~/.kube/kube-01.yaml
chmod 600 ~/.kube/kube-01.yaml
kubectl --kubeconfig ~/.kube/kube-01.yaml config set-cluster default --server=https://kube-01.<tailnet>.ts.net:6443

export KUBECONFIG=~/.kube/kube-01.yaml
kubectl get nodes
```

The API certificate is valid for that name because `tls-san` in the k3s config lists it. Back up `/var/lib/rancher/k3s/server/token` and `/var/lib/rancher/k3s/server/cred/` now: without the encryption key there, a datastore backup can't be restored.

## 3. Cluster add-ons

k3s already ships an ingress controller (Traefik), a default StorageClass (`local-path`) and a NetworkPolicy controller. Two adjustments are needed: make Traefik a plain ClusterIP Service, and make it trust the forwarded client IP that cloudflared sends.

**Helm** on the workstation: install it from your package manager (`pacman -S helm`, `brew install helm`) or with the [official script](https://helm.sh/docs/intro/install/).

**Traefik as ClusterIP.** With ServiceLB disabled, a `LoadBalancer` Service would sit in `<pending>` forever. [`traefik-config.yaml`](https://github.com/adrieng-ch/infra/blob/main/platform/traefik/traefik-config.yaml) makes it a ClusterIP Service and trusts forwarded IPs from the pod network (`10.42.0.0/16`), where cloudflared runs; k3s re-renders its bundled chart with these values.

```bash
kubectl apply -f platform/traefik/traefik-config.yaml
kubectl -n kube-system get svc traefik    # TYPE ClusterIP, port 80 and 443
```

**Storage.** `local-path` creates volumes under `/var/lib/rancher/k3s/storage` on the node, which is fine for one node. Check it is the default with `kubectl get storageclass`. If you add nodes later, switch stateful apps to Longhorn or NFS.

## 4. Cloudflare Tunnel

One tunnel with a wildcard route sends every `*.example.com` request to Traefik, and Traefik picks the app by `Host` header. If this tunnel owns the zone's wildcard DNS record, publishing a new app only takes an Ingress object. If other tunnels share the zone, each app also needs its own DNS record (4.2).

**4.1 Create the tunnel (dashboard)**

1. Zero Trust dashboard → **Networks → Tunnels → Create a tunnel** → type **Cloudflared** → name it `homelab`.
2. On the install screen, copy the long token after `--token` (starts with `eyJ`). Don't run the install command shown; the cluster will run cloudflared. A connector installed on the node joins the same tunnel and gets a share of the traffic, but it can't resolve `*.svc.cluster.local`, so every request it handles returns a 502 (see 4.3).
3. Add a **public hostname** (published application route): subdomain `*`, domain `example.com`, service type `HTTP`, URL `traefik.kube-system.svc.cluster.local:80`.
4. Repeat with an empty subdomain if you also want the apex `example.com` routed.

**4.2 Wildcard DNS.** Go to **DNS → Records** and confirm that a proxied `CNAME * → <TUNNEL_ID>.cfargotunnel.com` exists. If the dashboard didn't create it, add it yourself; the tunnel ID is shown on the tunnel's overview page.

The DNS record, not the tunnel's public-hostname route, decides which tunnel receives a hostname's traffic. A zone has only one `*` record, so if other tunnels also serve this domain, give each app on this cluster its own proxied `CNAME <app> → <TUNNEL_ID>.cfargotunnel.com`. A specific record always wins over the wildcard. The dashboard creates a record only when the name is free and never repoints an existing one, so after adding a hostname, check the record's target yourself, or run `cloudflared tunnel route dns --overwrite-dns homelab <app>.example.com`.

Universal SSL covers only **one** level, so `app.example.com` works but `app.dev.example.com` does not without an Advanced Certificate.

**4.3 Run cloudflared in the cluster.** Create manual secret 1:

```bash
kubectl create namespace cloudflared
kubectl -n cloudflared create secret generic tunnel-token --from-literal=token='eyJ...'
```

Then apply [`cloudflared.yaml`](https://github.com/adrieng-ch/infra/blob/main/platform/cloudflared/cloudflared.yaml). It runs two replicas, which keep the tunnel up during restarts.

```bash
kubectl apply -f platform/cloudflared/cloudflared.yaml
kubectl -n cloudflared logs deploy/cloudflared | grep -i "registered tunnel connection"
```

The tunnel's status in the dashboard should turn **Healthy**. Its connector list must show only the `cloudflared-…` pod names. A connector named after the node (for example `kube-01`) means cloudflared is also running on the host, usually from the dashboard's install command. Remove it with `sudo systemctl disable --now cloudflared.service cloudflared-update.timer`.

**4.4 Smoke test with whoami**

```yaml
apiVersion: v1
kind: Namespace
metadata: { name: demo }
---
apiVersion: apps/v1
kind: Deployment
metadata: { name: whoami, namespace: demo }
spec:
  selector: { matchLabels: { app: whoami } }
  template:
    metadata: { labels: { app: whoami } }
    spec:
      containers:
        - name: whoami
          image: traefik/whoami:v1.12.0
          ports: [{ containerPort: 80 }]
---
apiVersion: v1
kind: Service
metadata: { name: whoami, namespace: demo }
spec:
  selector: { app: whoami }
  ports: [{ port: 80, targetPort: 80 }]
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata: { name: whoami, namespace: demo }
spec:
  ingressClassName: traefik
  rules:
    - host: whoami.example.com
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service: { name: whoami, port: { number: 80 } }
```

Run `curl https://whoami.example.com`. It should print the pod's hostname and an `X-Forwarded-For` header with your public IP. TLS ends at Cloudflare's edge, and the hop from cloudflared to Traefik is plain HTTP inside the cluster. Also turn on **SSL/TLS → Edge Certificates → Always Use HTTPS**.

The pattern for every later app is the same: a Service plus an Ingress with `host: <name>.example.com`.

## 5. Vaultwarden account (hosted)

You don't run Vaultwarden: the secrets live in an account on the hosted instance `https://vault.vaultwarden.uk`. The cluster only runs the Bitwarden CLI that reads from it (step 7), so there is no admin token, volume or backup job to maintain here.

**5.1 Dedicated service account.** `bw serve` unlocks the **whole** vault of the account it logs in as and exposes it inside the cluster. Never point it at your personal vault. Create a second account, e.g. `eso+kube-01@yourdomain`, that holds only cluster secrets, with a long random master password. If the instance doesn't accept new signups, use the organization approach in 5.3 with an account you're allowed to create, or ask the instance's operator.

**5.2 API key.** Log in to the web vault as the service account → **Settings → Security → Keys → View API key**. Note the `client_id` and `client_secret`; you need them in step 7. Store them and the master password in your personal vault.

**5.3 Optional: manage secrets from your own account.** Create an organization `homelab` with a collection `kubernetes`, and give the service account read-only access to that collection. You then add and edit cluster secrets from your personal account, and ESO sees only that collection. This depends on the instance allowing organizations and invitations.

**5.4 What changes with a hosted instance**

- **Confidentiality:** the vault is encrypted on the client before upload, so the host stores ciphertext and never sees your master password.
- **Availability:** if `vault.vaultwarden.uk` is down, existing Kubernetes Secrets keep working; only new syncs and changed values wait.
- **Load:** be gentle with someone else's server. The CLI re-syncs every 10 minutes (7.2), and ExternalSecrets refresh hourly (8.2).
- **Terms:** check the instance's terms allow automated API access.

## 6. External Secrets Operator

Install ESO with Helm, including its CRDs. Use a chart new enough to serve the `external-secrets.io/v1` API, which every manifest below uses.

**In this repo, Flux does steps 6 and 7 for you**, with the chart version and values pinned in the repo (`platform/external-secrets/helmrelease.yaml`, `values.yaml`). The commands below show the equivalent by hand.

```bash
helm repo add external-secrets https://charts.external-secrets.io
helm repo update
helm install external-secrets external-secrets/external-secrets \
  --namespace external-secrets --create-namespace \
  --version <ESO_CHART_VERSION> \
  --set installCRDs=true

kubectl -n external-secrets get pods        # controller, webhook, cert-controller Running
kubectl get crd | grep external-secrets.io  # externalsecrets, clustersecretstores, ...
```

The controller pods carry the label `app.kubernetes.io/name=external-secrets`. The NetworkPolicy in the next step uses it to decide who may talk to the vault.

## 7. Connect ESO to Vaultwarden

A `bitwarden-cli` pod logs in as the service account, unlocks the vault, and serves it on port 8087. ESO's webhook provider calls that API, and a NetworkPolicy makes sure only ESO can reach it. The design follows the [ESO Bitwarden example](https://external-secrets.io/latest/examples/bitwarden/).

No custom image is needed. The pod runs the official `node` image: an init container installs `@bitwarden/cli` from npm into a shared volume with `npm ci`, and the start-up script comes from a ConfigMap. `npm ci` installs exactly the versions and hashes in a committed `package-lock.json` and runs no package scripts. That matters here: a plain `npm install` resolves the CLI's ~200 dependencies afresh on every pod start, so a bad release of any of them would run in the one pod that holds your unlocked vault.

**7.1 Credentials (manual secret 2)**

```bash
kubectl -n external-secrets create secret generic bitwarden-cli \
  --from-literal=BW_HOST='https://vault.vaultwarden.uk' \
  --from-literal=BW_CLIENTID='user.xxxxxxxx-...' \
  --from-literal=BW_CLIENTSECRET='...' \
  --from-literal=BW_PASSWORD='<service account master password>'
```

The CLI reaches the hosted instance outbound over HTTPS. The NetworkPolicy below only restricts _ingress_ to the pod, so it doesn't block that.

**7.2 Lockfile, ConfigMap, Deployment, Service, NetworkPolicy.** They are in [`platform/external-secrets/stores/`](https://github.com/adrieng-ch/infra/tree/main/platform/external-secrets/stores):

- `bitwarden-cli/package.json` and `package-lock.json` pin the CLI and its dependencies.
- `kustomization.yaml` turns both into a ConfigMap. Its name gets a content hash, so a version bump restarts the pod.
- `bitwarden-cli.yaml` holds the start-up script, the Deployment, its Service, and the NetworkPolicy that lets only ESO in: `bw serve` has no authentication of its own. Both `image:` lines are pinned to the same digest.

To write the lockfile from scratch, without installing anything:

```bash
cd platform/external-secrets/stores/bitwarden-cli
echo '{"private": true, "dependencies": {"@bitwarden/cli": "<BW_CLI_VERSION>"}}' > package.json
npm install --package-lock-only --ignore-scripts
```

```bash
kubectl apply -k platform/external-secrets/stores
kubectl -n external-secrets logs deploy/bitwarden-cli -c install-bw    # "added N packages in ..."
kubectl -n external-secrets logs deploy/bitwarden-cli                  # "Listening on all:8087" or similar
```

Each pod start downloads the CLI from npm, which takes 20 to 60 seconds; the startup probe allows 150. To upgrade the CLI, change the version in `package.json` and rerun the `npm install --package-lock-only` line (in this repo, Renovate does both), then re-apply.

**7.3 ClusterSecretStores.** [`cluster-secret-stores.yaml`](https://github.com/adrieng-ch/infra/blob/main/platform/external-secrets/stores/cluster-secret-stores.yaml) has two, each reading one part of a vault item: `bitwarden-login` for login fields (`username`, `password`, `totp`), `bitwarden-fields` for custom fields. In every `ExternalSecret`, `remoteRef.key` is the item's name or ID and `remoteRef.property` is the field name. A name must match exactly one item.

```bash
kubectl apply -f platform/external-secrets/stores/cluster-secret-stores.yaml
kubectl get clustersecretstores    # STATUS Valid, READY True
```

**Check the NetworkPolicy works.** A random pod must **not** reach the API:

```bash
kubectl run nettest --rm -it --image=busybox --restart=Never -- \
  wget -T 5 -qO- http://bitwarden-cli.external-secrets.svc.cluster.local:8087/status
# expected: timeout. If you get JSON back, your vault is exposed; fix the policy before continuing.
```

## 8. Your first ExternalSecret

Store a secret in Vaultwarden, reference it by item ID, and ESO writes a normal Kubernetes Secret. Updates propagate at the next refresh.

**8.1 Create the item.** Logged in as `eso` (or in the shared `kubernetes` collection), create a **Login** item `demo-db` with username `app`, a generated password, and a custom text field `database` = `appdb`. Open the item and copy its ID: it is the `itemId=` value in the browser URL.

**8.2 Apply the ExternalSecret**

```yaml
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata: { name: demo-db, namespace: demo }
spec:
  refreshInterval: 1h
  secretStoreRef: { kind: ClusterSecretStore, name: bitwarden-login }
  target:
    name: demo-db
    creationPolicy: Owner
  data:
    - secretKey: username
      remoteRef: { key: <ITEM_ID>, property: username }
    - secretKey: password
      remoteRef: { key: <ITEM_ID>, property: password }
    - secretKey: database
      sourceRef:
        storeRef: { kind: ClusterSecretStore, name: bitwarden-fields }
      remoteRef: { key: <ITEM_ID>, property: database }
```

```bash
kubectl apply -f demo-db.yaml
kubectl -n demo get externalsecret demo-db         # STATUS SecretSynced
kubectl -n demo get secret demo-db -o jsonpath='{.data.password}' | base64 -d
```

To force an immediate refresh after you change the item, annotate the ExternalSecret: `kubectl -n demo annotate externalsecret demo-db force-sync=$(date +%s) --overwrite`. The new value can lag by up to 10 minutes, because `bw serve` only re-syncs at its liveness probe.

**8.3 What to do with the two bootstrap secrets**

| Secret                           | Move into Vaultwarden? | Why                                                                       |
| -------------------------------- | ---------------------- | ------------------------------------------------------------------------- |
| `cloudflared/tunnel-token`       | Optional               | Safe to migrate: the running pods keep their token if Vaultwarden is down |
| `external-secrets/bitwarden-cli` | No                     | ESO needs it to reach Vaultwarden at all                                  |

To migrate the tunnel token, store it in a Vaultwarden item as a custom field `token`. Then run `kubectl -n cloudflared delete secret tunnel-token` and immediately apply an ExternalSecret with `target.name: tunnel-token` that reads it via `bitwarden-fields`. Keep the remaining secret's values (API key and master password) in your personal vault and in an offline copy, as your break-glass kit.

## 9. Backups, hardening, troubleshooting

The manifests in git rebuild the cluster, and the secrets live on `vault.vaultwarden.uk`, so there is no Vaultwarden data on the server to back up. Two things on the server do need backups once you add them: the shared Postgres (WAL and nightly base backups to R2) and the k3s datastore (a nightly encrypted archive to R2). Both are set up and restored in [03-backup-restore.md](03-backup-restore.md). What this section adds is your own copy of the vault, in case the hosted service goes away.

**9.1 Export the vault regularly.** From your laptop, as the account that owns the cluster secrets (the service account, or yours if you use the organization from 5.3):

```bash
bw config server https://vault.vaultwarden.uk
bw login
bw export --format encrypted_json --password '<export password>' --output ./vault-$(date +%F).json
bw logout
```

Keep the export off the server, and take a new one after you add secrets. A password-protected export can be imported into any Bitwarden-compatible server, including a self-hosted Vaultwarden, if you ever need to move.

**9.2 Hardening checklist**

- [ ] The service account holds only cluster secrets; your personal vault is a separate account
- [ ] Two-factor login on your personal account
- [ ] `nettest` pod from 7.3 times out against `bitwarden-cli`
- [ ] `sudo ufw status` on the server shows only SSH allowed from outside
- [ ] `ss -tlnp` shows nothing public on 80, 443 or 6443
- [ ] All image tags and chart versions pinned; the Renovate GitHub app is installed on the repo (`renovate.json`)
- [ ] An encrypted vault export (9.1) is stored off the server
- [ ] Postgres and k3s backups run and a restore has been tested once ([03-backup-restore.md](03-backup-restore.md))
- [ ] Break-glass kit stored offline: tunnel token, service account API key and master password, k3s `server/token` and `server/cred/`, the age key for k3s backups

**9.3 Troubleshooting**

| Symptom                                                           | Likely cause                                                  | Check / fix                                                                                                |
| ----------------------------------------------------------------- | ------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------- |
| Cloudflare error 1033                                             | Tunnel not connected                                          | `kubectl -n cloudflared logs deploy/cloudflared`; wrong token → recreate the secret                        |
| Cloudflare 502                                                    | cloudflared can't reach Traefik                               | Route URL must be `traefik.kube-system.svc.cluster.local:80`; `kubectl -n kube-system get svc traefik`     |
| Cloudflare 502, pods' cloudflared logs no errors                  | A connector outside the cluster (on the node) got the request | Tunnel's connector list: only `cloudflared-…` pods allowed; disable the host's `cloudflared.service` (4.3) |
| Hostname 502s or goes to the wrong app, other tunnels on the zone | DNS record points at another tunnel                           | **DNS → Records**: CNAME must be `<TUNNEL_ID>.cfargotunnel.com` of this tunnel (4.2)                       |
| `Could not resolve host` for a new app                            | No DNS record and no wildcard for this tunnel                 | Add a proxied CNAME to this tunnel (4.2)                                                                   |
| Traefik `404 page not found`                                      | No Ingress matches the host                                   | `host:` spelled exactly; `ingressClassName: traefik` set                                                   |
| SSL error on `a.b.example.com`                                    | Universal SSL covers one level only                           | Use a single-level name, or buy an Advanced Certificate                                                    |
| `bitwarden-cli` logs HTTP 429 or login throttling                 | Too many requests to the hosted server                        | Keep the liveness probe at 600 s; don't set `refreshInterval` below `1h`                                   |
| `bitwarden-cli` CrashLoopBackOff                                  | Bad API key or password, or `BW_HOST` unreachable             | `kubectl -n external-secrets logs deploy/bitwarden-cli --previous`                                         |
| `bitwarden-cli` stuck in `Init` or `Init:Error`                   | npm can't download the CLI, or the version doesn't exist      | `kubectl -n external-secrets logs deploy/bitwarden-cli -c install-bw`                                      |
| ESO errors with HTTP 403 from the CLI                             | Host-header allowlist in CLI ≥ 2026.6.0                       | `bw serve --hostname all`                                                                                  |
| ExternalSecret `SecretSyncedError`                                | Wrong item ID or field name, or the store isn't Valid         | `kubectl describe externalsecret <name>`; `kubectl get clustersecretstores`                                |
| ESO times out reaching the CLI                                    | NetworkPolicy label mismatch                                  | `kubectl -n external-secrets get pods --show-labels`; the policy must match the controller's labels        |
| Item changed but the Secret is stale                              | CLI cache not synced yet                                      | Wait 10 min, or `force-sync` annotation (8.2)                                                              |

Next: [02-platform-services.md](02-platform-services.md) adds the Tailscale operator, the shared Postgres with backups, monitoring and k3s upgrades.
