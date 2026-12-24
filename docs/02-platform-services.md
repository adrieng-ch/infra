# Platform services: Tailscale operator, Postgres, monitoring, upgrades

_As of 2026-10-26_

This guide picks up after [01-kubernetes.md](01-kubernetes.md). The cluster then has the tunnel, Traefik and ESO; this guide adds the shared services apps build on: tailnet-only access to cluster Services, a shared Postgres with backups, monitoring with alerts to Discord, and k3s upgrades. All of them are installed by `./bootstrap.sh`; this guide explains what each step needs from you and how to use the result.

| Component                  | What it gives you                                                   | Namespace      | In this repo                  |
| -------------------------- | ------------------------------------------------------------------- | -------------- | ----------------------------- |
| Tailscale operator         | A tailnet device per annotated Service (`postgres`, `grafana`)      | tailscale      | `platform/tailscale-operator` |
| cert-manager               | mTLS certificates between the CNPG operator and its backup plugin   | cert-manager   | `platform/cert-manager`       |
| CloudNativePG + Barman     | The `db-postgres` cluster, continuous backups to R2                 | cnpg-system    | `platform/cnpg`               |
| Shared Postgres            | One database and login role per app                                 | databases      | `platform/databases`          |
| kube-prometheus-stack      | Prometheus, Alertmanager → Discord, Grafana on the tailnet          | monitoring     | `platform/monitoring`         |
| system-upgrade-controller  | k3s upgrades from a version number in git                           | system-upgrade | `platform/system-upgrade`     |

## 1. Before you run bootstrap.sh

Everything below comes from Vaultwarden through ESO, except two values that live in the repo. Create these first; `bootstrap.sh` stops at the first one it can't find.

**1.1 Vaultwarden items** (readable by the ESO service account, 5.1 in the previous guide)

| Item                 | Type  | Contents                                                                                     | Used by                    |
| -------------------- | ----- | -------------------------------------------------------------------------------------------- | -------------------------- |
| `tailscale-operator` | Login | username = OAuth client ID, password = client secret (`tskey-client-...`)                    | Tailscale operator         |
| `r2-postgres-backup` | Login | username = R2 access key ID, password = secret access key                                    | Postgres backups           |
| `alertmanager`       | any   | custom fields `discord_webhook_url`, `healthchecks_url`                                      | Alertmanager               |
| `grafana-admin`      | Login | username = `admin`, password = long random                                                   | Grafana                    |
| `postgres-<app>`     | Login | username = app name, password = long random alphanumeric                                     | one per app (section 4)    |
| `ghcr-pull`          | Login | username = GitHub user, password = classic PAT with only `read:packages`                     | private images             |

The items are looked up **by name**, so each name must match exactly one item the account can see.

**1.2 Tailscale.** Add the `tag:k8s*` tag owners and the Postgres/Grafana grants to the tailnet policy; the full policy is in [00-server-from-scratch.md](00-server-from-scratch.md), step 4.1. Then, in the admin console's settings, create an **OAuth client** with the scopes **Devices → Core (write)** and **Keys → Auth Keys (write)**, tagged `tag:k8s-operator`. Its ID and secret go in the `tailscale-operator` item.

**1.3 Cloudflare R2.** In the dashboard → **R2**, create the bucket `kube-01-postgres`. Under **Manage API tokens**, create a token with **Object Read & Write** on that bucket only. Put the account ID shown on the R2 overview page into `platform/databases/object-store.yaml` in place of `<R2_ACCOUNT_ID>`; it is not a secret.

**1.4 Discord and healthchecks.io**

- Discord: channel settings → **Integrations → Webhooks → New Webhook**, copy the URL into `discord_webhook_url`.
- [healthchecks.io](https://healthchecks.io): create a check with a **1-minute period and 10-minute grace**, and copy its ping URL into `healthchecks_url`. Alertmanager pings it every minute through the always-firing `Watchdog` alert. When the pings stop, healthchecks.io emails you. That is how you hear about the cluster being down even though the cluster sends the alerts.
- Cloudflare: Zero Trust → **Settings → Notifications → Add**, type **Tunnel health alert**, for the `homelab` tunnel. It covers the case where the whole node is gone, which no in-cluster alert can.

**1.5 Run it**

```bash
ssh kube-01                 # in another terminal: opens the 6443 tunnel
./bootstrap.sh              # all steps, in order; safe to re-run
./bootstrap.sh monitoring   # or just one step
```

## 2. Tailscale operator

The operator joins the tailnet as `tailscale-operator` and watches for Services annotated `tailscale.com/expose: "true"`. For each one it starts a proxy pod in the `tailscale` namespace, which joins the tailnet as its own device under the hostname and tag from the annotations:

```yaml
metadata:
  annotations:
    tailscale.com/expose: "true"
    tailscale.com/hostname: postgres     # → postgres.<tailnet>.ts.net
    tailscale.com/tags: tag:k8s-db       # the tailnet policy decides who may connect
```

The tailnet policy decides who reaches these devices. Nothing is published on the node or to the internet. In this repo the operator exposes `postgres` (`platform/databases/postgres-tailnet.yaml`) and `grafana` (`platform/monitoring/values.yaml`). The cube-db repo exposes `cstimer` with an Ingress of class `tailscale`, which also gets an HTTPS certificate; that needs **HTTPS Certificates** enabled once under **DNS** in the Tailscale admin console.

The `tailscale` namespace has no default-deny NetworkPolicy. The proxies receive WireGuard packets directly from peers, and a policy would force those connections onto DERP relays. The namespaces behind the proxies (`databases`, `monitoring`) allow the `tailscale` namespace explicitly, and only on the exposed port.

## 3. Shared Postgres

`db-postgres` in the `databases` namespace is one Postgres 18 instance, run by the CloudNativePG operator, that every app shares. Apps connect to `db-postgres-rw.databases.svc.cluster.local:5432`. You can reach it from your laptop at `postgres.<tailnet>.ts.net:5432`.

Who can connect is decided in `platform/databases/networkpolicy.yaml`: namespaces labelled `postgres-access: "true"`, the operator, the Tailscale proxy, and Prometheus (metrics port only).

**Backups.** The Barman Cloud plugin archives each WAL segment to R2 as soon as Postgres closes it (at least every 5 minutes while there are writes) and takes a full base backup every night at 03:00. Together they let you restore to any second in the last 30 days. Check that it works:

```bash
kubectl -n databases get backups                          # one per night, PHASE completed
kubectl -n databases get cluster db-postgres -o jsonpath='{.status.conditions[?(@.type=="ContinuousArchiving")].status}'   # True
```

Restoring, and testing a restore, is in [03-backup-restore.md](03-backup-restore.md).

**Upgrades.** Renovate bumps the minor version (`18.6` → `18.7`) and CNPG restarts the instance on the new image, which means a few seconds of downtime. A major version (`19`) is never a tag change. It needs either CNPG's `pg_upgrade` support or an import into a new cluster, so Renovate is configured to skip major versions.

## 4. Adding an app

**4.1 Its database.** Make three additions in `platform/databases`, all named after the app (`wca` is the existing example):

1. A Vaultwarden Login item `postgres-<app>` (username = app name, generated alphanumeric password).
2. In `postgres-credentials.yaml`, a copy of the `db-wca-credentials` ExternalSecret.
3. In `postgres-cluster.yaml`, a role under `managed.roles`, plus a `Database` object.

The app's own repo labels its namespace `postgres-access: "true"` (and `ghcr-pull: "true"` for private images). It builds its `DATABASE_URL` from the same Vaultwarden item, so the password lives in exactly one place.

**4.2 Its deployment.** New apps deploy with Flux: see [04-flux.md](04-flux.md), section 4. The rest of this section is for apps that still deploy from GitHub Actions (`wca`, `lauzhack`). Copy `apps/wca` to `apps/<app>`, replace the namespace everywhere, and add the directory to the root `kustomization.yaml`. After the app repo has created the namespace, run `./bootstrap.sh apps`. Then build the GitHub repo's `KUBECONFIG` secret from the token:

```bash
NS=<app>
TOKEN=$(kubectl -n $NS get secret github-deployer-token -o jsonpath='{.data.token}' | base64 -d)
CA=$(kubectl -n $NS get secret github-deployer-token -o jsonpath='{.data.ca\.crt}')
cat <<EOF > kubeconfig-$NS.yaml
apiVersion: v1
kind: Config
clusters:
  - name: kube-01
    cluster: { server: "https://kube-01.<tailnet>.ts.net:6443", certificate-authority-data: "$CA" }
users:
  - name: github-deployer
    user: { token: "$TOKEN" }
contexts:
  - name: $NS
    context: { cluster: kube-01, user: github-deployer, namespace: $NS }
current-context: $NS
EOF
gh secret set KUBECONFIG --repo <owner>/<repo> < kubeconfig-$NS.yaml && rm kubeconfig-$NS.yaml
```

The workflow joins the tailnet as `tag:ci`, which may only reach port 6443 on `tag:server`.

**4.3 Rotating a deploy token.** The token never expires on its own. Rotate it once a year, or immediately if the repo secret may have leaked: delete the Secret, and Kubernetes invalidates the old token right away.

```bash
kubectl -n <app> delete secret github-deployer-token
./bootstrap.sh apps                    # recreates it; the token controller fills in a new token
# then rebuild and upload KUBECONFIG as in 4.2
```

## 5. Monitoring and alerts

kube-prometheus-stack runs Prometheus (7 days or 4 GB of history), Alertmanager, Grafana, kube-state-metrics and node-exporter. Budget about 1 GB of memory for all of it; the requests and limits are in `values.yaml`. Prometheus picks up every `ServiceMonitor`, `PodMonitor` and `PrometheusRule` in the cluster, whatever its labels.

**Grafana.** Open `http://grafana` from a device on the tailnet and log in with the `grafana-admin` item. Dashboards for Kubernetes, the node and CloudNativePG are loaded automatically. Any ConfigMap labelled `grafana_dashboard: "1"`, in any namespace, adds another.

**What alerts you, and where**

| Alert source                                        | Examples                                                                       | Goes to                    |
| --------------------------------------------------- | ------------------------------------------------------------------------------ | -------------------------- |
| kube-prometheus-stack defaults                      | Pod crash looping, Deployment unavailable, node disk filling, memory pressure  | Discord                    |
| `platform/monitoring/rules.yaml`                    | Tunnel down, ExternalSecret not syncing, Postgres down, backup too old         | Discord                    |
| `Watchdog` (always firing)                          | Stops arriving when the cluster or Alertmanager is down                        | healthchecks.io → email    |
| k3s backup timer (`node/k3s-backup`)                | Nightly backup missed or failed                                                | healthchecks.io → email    |
| Cloudflare tunnel health notification               | Tunnel unhealthy, including when the whole node is gone                        | Cloudflare → email         |

To test the Discord path, port-forward Alertmanager and send a test alert:

```bash
kubectl -n monitoring port-forward svc/kube-prometheus-stack-alertmanager 9093 &
curl -XPOST localhost:9093/api/v2/alerts -H 'Content-Type: application/json' \
  -d '[{"labels":{"alertname":"TestAlert","severity":"warning"}}]'
# a message appears in the Discord channel within about 30 seconds
```

To add an alert, put a rule in `platform/monitoring/rules.yaml`, or in a `PrometheusRule` next to the component it watches, and give it a `severity` label of `warning` or `critical`.

## 6. NetworkPolicies

Every platform namespace except `tailscale` (section 2) denies ingress by default. Each one then allows only:

- **its webhook port**, from anywhere, because the API server calls admission webhooks from the node;
- **its metrics port**, from the `monitoring` namespace;
- **whatever the component itself serves**, from the namespaces that use it.

Traffic from the node itself, such as kubelet probes, is always allowed by k3s's policy controller. App namespaces keep their policies in their own repos.

When you add a component, add its allow rules in the same change. A missing rule shows up as a timeout and never as an error message. Debug with `kubectl get networkpolicy -A` and a test pod:

```bash
kubectl -n <namespace> run nettest --rm -it --image=busybox --restart=Never -- wget -T 5 -qO- http://<service>:<port>/
```

## 7. Upgrades

**Charts, images, k3s.** Renovate opens pull requests on Saturday mornings for chart versions in `bootstrap.sh`, image tags and digests, the Bitwarden CLI, the Postgres minor version, and the k3s version. Install the [Renovate GitHub app](https://github.com/apps/renovate) on the repo once. After merging, apply the change:

| Change in                          | Apply with                                     |
| ---------------------------------- | ---------------------------------------------- |
| `bootstrap.sh` chart version       | `./bootstrap.sh <step>`                        |
| a manifest under `platform/`       | `kubectl apply -k platform/<component>`        |
| `platform/system-upgrade/plan.yaml` | take a k3s backup, then `./bootstrap.sh system-upgrade` |

**k3s.** The system-upgrade-controller compares the node's version with `version:` in `plan.yaml`. If they differ, it cordons the node and runs the k3s upgrade image, which swaps the binary and restarts k3s. Pods keep running, and the API is unavailable for about a minute. `bootstrap.sh` refuses a Plan version that is older than the node's (that would be a downgrade) or that skips a Kubernetes minor version. Watch the upgrade with:

```bash
kubectl -n system-upgrade get plans,jobs
kubectl get nodes        # VERSION changes, then the node is uncordoned
```

**The OS** still updates itself through unattended-upgrades and reboots at 04:00 when needed ([00-server-from-scratch.md](00-server-from-scratch.md), 2.1). The nightly backups run before that: Postgres at 03:00, k3s at 03:30.
