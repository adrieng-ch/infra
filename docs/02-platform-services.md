# Platform services: Tailscale operator, Postgres, monitoring, upgrades

_As of 2026-12-25_

This guide picks up after [01-kubernetes.md](01-kubernetes.md). The cluster then has the tunnel, Traefik and ESO; this guide adds the shared services apps build on: tailnet-only access to cluster Services, a shared Postgres with backups, monitoring with alerts to Discord, and k3s upgrades. Flux installs all of them from `platform/` (`clusters/kube-01/platform.yaml` sets the order); this guide explains what each one needs from you and how to use the result.

| Component                 | What it gives you                                                 | Namespace                 | In this repo                  |
| ------------------------- | ----------------------------------------------------------------- | ------------------------- | ----------------------------- |
| Tailscale operator        | A tailnet device per annotated Service or Ingress (`postgres`, …) | tailscale                 | `platform/tailscale-operator` |
| cert-manager              | mTLS certificates between the CNPG operator and its backup plugin | cert-manager              | `platform/cert-manager`       |
| CloudNativePG + Barman    | The `db-postgres` cluster, continuous backups to R2               | cnpg-system               | `platform/cnpg`               |
| Shared Postgres           | One database and login role per app                               | databases                 | `platform/databases`          |
| kube-prometheus-stack     | Prometheus, Alertmanager → Discord, Grafana on the tailnet        | monitoring                | `platform/monitoring`         |
| Loki + Alloy              | 7 days of pod logs, node journal and Kubernetes events in Grafana | monitoring, node-exporter | `platform/logging`            |
| system-upgrade-controller | k3s upgrades from a version number in git                         | system-upgrade            | `platform/system-upgrade`     |

## 1. Before Flux installs them

Everything below comes from Vaultwarden through ESO, except two values that live in the repo. Create these first; a component whose item is missing stays not ready, and Flux reports it in `flux get kustomizations` and on Discord.

**1.1 Vaultwarden items** (readable by the ESO service account, 5.1 in the previous guide)

| Item                 | Type  | Contents                                                                           | Used by                            |
| -------------------- | ----- | ---------------------------------------------------------------------------------- | ---------------------------------- |
| `tailscale-operator` | Login | username = OAuth client ID, password = client secret (`tskey-client-...`)          | Tailscale operator                 |
| `r2-postgres-backup` | Login | username = R2 access key ID, password = secret access key                          | Postgres backups                   |
| `alertmanager`       | any   | custom fields `discord_webhook_url`, `healthchecks_url`                            | Alertmanager, Flux                 |
| `grafana-admin`      | Login | username = `admin`, password = long random                                         | Grafana                            |
| `postgres-<app>`     | Login | username = app name, password = long random alphanumeric                           | one per app (section 4)            |
| `ghcr-pull`          | Login | username = GitHub user, password = classic PAT with only `read:packages`           | private images                     |
| `flux-webhook`       | Login | password = long random; signs GitHub's webhooks                                    | Flux ([04](04-flux.md), section 5) |
| `flux-github-status` | Login | password = fine-grained token, only "Commit statuses: Read and write" on this repo | commit checks                      |
| `backend-wca`        | any   | custom fields `WCA_CLIENT_ID`, `WCA_CLIENT_SECRET`, `SESSION_SECRET`               | wca                                |
| `backend-cube-db`    | any   | custom field `API_TOKEN` (16+ characters)                                          | cube-db                            |
| `backend-lauzhack`   | any   | custom field `ADMIN_TOKEN`                                                         | lauzhack                           |

The items are looked up **by name**, so each name must match exactly one item the account can see.

**1.2 Tailscale.** Add the `tag:k8s*` tag owners and the Postgres/Grafana grants to the tailnet policy; the full policy is in [00-server-from-scratch.md](00-server-from-scratch.md), step 4.1. Then, in the admin console's settings, create an **OAuth client** with the scopes **Devices → Core (write)** and **Keys → Auth Keys (write)**, tagged `tag:k8s-operator`. Its ID and secret go in the `tailscale-operator` item.

**1.3 Cloudflare R2.** In the dashboard → **R2**, create the bucket `kube-01-postgres`. Under **Manage API tokens**, create a token with **Object Read & Write** on that bucket only. Put the account ID shown on the R2 overview page into the `endpointURL` in `platform/databases/object-store.yaml` (already set for kube-01); it is not a secret.

**1.4 Discord and healthchecks.io**

- Discord: channel settings → **Integrations → Webhooks → New Webhook**, copy the URL into `discord_webhook_url`.
- [healthchecks.io](https://healthchecks.io): create a check with a **1-minute period and 10-minute grace**, and copy its ping URL into `healthchecks_url`. Alertmanager pings it every minute through the always-firing `Watchdog` alert. When the pings stop, healthchecks.io emails you. That is how you hear about the cluster being down even though the cluster sends the alerts.
- Cloudflare: Zero Trust → **Settings → Notifications → Add**, type **Tunnel health alert**, for the `homelab` tunnel. It covers the case where the whole node is gone, which no in-cluster alert can.

**1.5 Run it.** On a new cluster, `./bootstrap.sh` installs Flux and Flux does the rest. Follow it with:

```bash
flux get kustomizations --watch   # each component turns Ready in dependency order
flux get helmreleases -A          # the charts
```

## 2. Tailscale operator

The operator joins the tailnet as `tailscale-operator` and watches for Services annotated `tailscale.com/expose: "true"`. For each one it starts a proxy pod in the `tailscale` namespace, which joins the tailnet as its own device under the hostname and tag from the annotations:

```yaml
metadata:
  annotations:
    tailscale.com/expose: "true"
    tailscale.com/hostname: postgres # → postgres.<tailnet>.ts.net
    tailscale.com/tags: tag:k8s-db # the tailnet policy decides who may connect
```

The tailnet policy decides who reaches these devices. Nothing is published on the node or to the internet. In this repo the operator exposes `postgres` (`platform/databases/postgres-tailnet.yaml`). Web UIs use an Ingress of class `tailscale` instead, which also gets an HTTPS certificate: `grafana` (`platform/monitoring/values.yaml`) and `cstimer` (`apps/cube-db/ingress.yaml`); that needs **HTTPS Certificates** enabled once under **DNS** in the Tailscale admin console.

The `tailscale` namespace has no default-deny NetworkPolicy. The proxies receive WireGuard packets directly from peers, and a policy would force those connections onto DERP relays. The namespaces behind the proxies (`databases`, `monitoring`) allow the `tailscale` namespace explicitly, and only on the exposed port.

## 3. Shared Postgres

`db-postgres` in the `databases` namespace is one Postgres 18 instance, run by the CloudNativePG operator, that every app shares. Apps connect to `db-postgres-rw.databases.svc.cluster.local:5432`. You can reach it from your laptop at `postgres.<tailnet>.ts.net:5432`.

Who can connect is decided in `platform/databases/networkpolicy.yaml`: namespaces labelled `postgres-access: "true"`, the operator, the Tailscale proxy, and Prometheus (metrics port only).

**Backups.** The Barman Cloud plugin archives each WAL segment to R2 as soon as Postgres closes it (at least every 5 minutes while there are writes) and takes a full base backup every night at 01:00 UTC (02:00 in winter, 03:00 in summer on the node). Together they let you restore to any second in the last 30 days. Check that it works:

```bash
kubectl -n databases get backups                          # one per night, PHASE completed
kubectl -n databases get cluster db-postgres -o jsonpath='{.status.conditions[?(@.type=="ContinuousArchiving")].status}'   # True
```

Restoring, and testing a restore, is in [03-backup-restore.md](03-backup-restore.md).

**Upgrades.** Renovate bumps the minor version (`18.6` → `18.7`) and CNPG restarts the instance on the new image, which means a few seconds of downtime. A major version (`19`) is never a tag change. It needs either CNPG's `pg_upgrade` support or an import into a new cluster, so Renovate is configured to skip major versions.

## 4. Adding an app

**4.1 Its database.** `./ops new-app <app> --postgres` writes items 2 and 3 below for a new app. For an existing one, make them by hand in `platform/databases`, all named after the app (`wca` is the existing example):

1. A Vaultwarden Login item `postgres-<app>` (username = app name, generated alphanumeric password).
2. In `postgres-credentials.yaml`, a copy of the `db-wca-credentials` ExternalSecret.
3. In `postgres-cluster.yaml`, a role under `managed.roles`, plus a `Database` object.

Its namespace (`apps/<app>/namespace.yaml`) is labelled `postgres-access: "true"` (and `ghcr-pull: "true"` for private images). It builds its `DATABASE_URL` from the same Vaultwarden item, so the password lives in exactly one place.

**4.2 Its deployment.** Every app deploys with Flux: see [04-flux.md](04-flux.md), section 4. App repos need no cluster access.

## 5. Monitoring and alerts

kube-prometheus-stack runs Prometheus (7 days or 4 GB of history), Alertmanager, Grafana, kube-state-metrics and node-exporter. Budget about 1 GB of memory for all of it; the requests and limits are in `values.yaml`. Prometheus picks up every `ServiceMonitor`, `PodMonitor` and `PrometheusRule` in the cluster, whatever its labels.

**Grafana.** Open `https://grafana.<tailnet>.ts.net` from a device on the tailnet and log in with the `grafana-admin` item. Dashboards for Kubernetes, the node and CloudNativePG are loaded automatically. Any ConfigMap labelled `grafana_dashboard: "1"`, in any namespace, adds another.

**What alerts you, and where**

| Alert source                              | Examples                                                                      | Goes to                 |
| ----------------------------------------- | ----------------------------------------------------------------------------- | ----------------------- |
| kube-prometheus-stack defaults            | Pod crash looping, Deployment unavailable, node disk filling, memory pressure | Discord                 |
| `platform/monitoring/grafana-alerts.yaml` | App and Flux error logs, out-of-memory kills                                  | Discord                 |
| `platform/monitoring/rules.yaml`          | Tunnel down, ExternalSecret not syncing, Postgres down, backup too old        | Discord                 |
| `Watchdog` (always firing)                | Stops arriving when the cluster or Alertmanager is down                       | healthchecks.io → email |
| k3s backup timer (`node/k3s-backup`)      | Nightly backup missed or failed                                               | healthchecks.io → email |
| Cloudflare tunnel health notification     | Tunnel unhealthy, including when the whole node is gone                       | Cloudflare → email      |

Each firing alert in Discord has a **Silence** link, which opens Grafana with the silence filled in.

To test the Discord path, run `./ops test-alert`: a message appears in the channel within about 30 seconds.

To add an alert, put a rule in `platform/monitoring/rules.yaml`, or in a `PrometheusRule` next to the component it watches, and give it a `severity` label of `warning` or `critical`.

## 6. NetworkPolicies

Every platform namespace except `tailscale` (section 2) denies ingress by default. Each one then allows only:

- **its webhook port**, from anywhere, because the API server calls admission webhooks from the node;
- **its metrics port**, from the `monitoring` namespace;
- **whatever the component itself serves**, from the namespaces that use it.

Traffic from the node itself, such as kubelet probes, is always allowed by k3s's policy controller. Each app's policies are next to its Deployment in `apps/<app>/`.

When you add a component, add its allow rules in the same change. A missing rule shows up as a timeout and never as an error message. Debug with `kubectl get networkpolicy -A` and a test pod:

```bash
kubectl -n <namespace> run nettest --rm -it --image=busybox --restart=Never -- wget -T 5 -qO- http://<service>:<port>/
```

## 7. Upgrades

**Charts, images, k3s.** Renovate opens pull requests on Saturday mornings for chart versions in the `helmrelease.yaml` files, image tags and digests, Flux itself, the Bitwarden CLI, the Postgres minor version, and the k3s version. Install the [Renovate GitHub app](https://github.com/apps/renovate) on the repo once. Merging is deploying: Flux applies the change within a few minutes. Watch it with `flux get helmreleases -A` or `flux get kustomizations`.

A k3s bump upgrades the node as soon as it's merged. The nightly k3s backup covers it; for a minor version, take one by hand first (`./ops backup-now`).

**k3s.** The system-upgrade-controller compares the node's version with `version:` in `plan.yaml`. If they differ, it cordons the node and runs the k3s upgrade image, which swaps the binary and restarts k3s. Pods keep running, and the API is unavailable for about a minute. CI refuses a Plan version that is older than main's (that would be a downgrade) or that skips a Kubernetes minor version. Watch the upgrade with:

```bash
kubectl -n system-upgrade get plans,jobs
kubectl get nodes        # VERSION changes, then the node is uncordoned
```

**The OS** updates itself through unattended-upgrades. It only reboots by itself, at 04:00, if you added the `52unattended-upgrades-local` file from [00-server-from-scratch.md](00-server-from-scratch.md), 2.1; without it, a new kernel waits until you reboot (`ls /var/run/reboot-required` on the node). The nightly backups run before 04:00: Postgres at 01:00 UTC (02:00 or 03:00 on the node), k3s at 03:30.
