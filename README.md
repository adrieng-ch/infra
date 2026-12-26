# infra

Everything that runs on `kube-01`, a single-node k3s cluster: the guides to build it, the shared platform components, and how the apps run on it. App repos hold code and build images. Flux applies everything here: the platform from `platform/` and every app from `apps/`.

## Where everything is

**Apps**

| What              | URL                                        | Reachable from |
| ----------------- | ------------------------------------------ | -------------- |
| WCA announcements | <https://wca.adrieng.ch>                   | internet       |
| LauzHack signage  | <https://lauzhack.adrieng.ch>              | internet       |
| cstimer           | <https://cstimer.tail877c01.ts.net>        | tailnet        |
| cube-db stats     | <https://cstimer.tail877c01.ts.net/stats/> | tailnet        |
| Postgres          | `postgres.tail877c01.ts.net:5432`          | tailnet        |

**Running the cluster**

| What              | URL                                           | Notes                                                                                              |
| ----------------- | --------------------------------------------- | -------------------------------------------------------------------------------------------------- |
| Grafana           | <https://grafana.tail877c01.ts.net>           | tailnet; dashboards, logs (Explore → Loki), alerts; login `grafana-admin`                          |
| Kubernetes API    | `https://kube-01.tail877c01.ts.net:6443`      | tailnet; `kubectl`, `flux get all`                                                                 |
| Flux webhook      | <https://flux.adrieng.ch/hook/…>              | internet; GitHub only, signed requests                                                             |
| Alerts            | Discord channel with the Alertmanager webhook | Alertmanager and Flux errors                                                                       |
| healthchecks.io   | <https://healthchecks.io/projects/>           | `kube-01 alertmanager` (cluster alive), `kube-01 k3s-backup` (nightly); emails when pings stop     |
| UptimeRobot       | <https://dashboard.uptimerobot.com>           | wca and lauzhack from outside                                                                      |
| Cloudflare        | <https://dash.cloudflare.com>                 | DNS for adrieng.ch; Zero Trust → Tunnels → `homelab`; R2 buckets `kube-01-postgres`, `kube-01-k3s` |
| Tailscale         | <https://login.tailscale.com/admin/machines>  | devices, access controls, OAuth clients                                                            |
| Vaultwarden       | <https://vault.vaultwarden.uk>                | every secret the cluster uses                                                                      |
| GitHub: this repo | <https://github.com/adrieng-ch/infra>         | commit checks show what Flux applied; Settings → Webhooks shows deliveries                         |
| GitHub: images    | <https://github.com/orgs/adrieng-ch/packages> | GHCR, one package per app image                                                                    |
| Renovate          | the "Dependency Dashboard" issue in this repo | pending updates                                                                                    |

The healthchecks.io ping URLs are kept out of git on purpose: anyone with one could keep a check green. They live in Vaultwarden (`alertmanager`, field `healthchecks_url`) and in `/etc/k3s-backup/env` on the node.

```
docs/                       build guides, read in order
  00-server-from-scratch    VPS → hardened SSH over Tailscale
  01-kubernetes             k3s, Cloudflare Tunnel, Vaultwarden-backed External Secrets
  02-platform-services      Tailscale operator, shared Postgres, monitoring, upgrades
  03-backup-restore         what is backed up, and every restore procedure
  04-flux                   how apps deploy from this repo
platform/<component>/       one folder per shared component (manifests, HelmRelease, Helm values)
apps/<app>/                 each app's manifests, deployed by Flux
clusters/kube-01/           Flux: its controllers, chart sources, and what it syncs in which order
node/k3s-backup/            systemd timer on the node: encrypted k3s datastore backup to R2
ops                         everyday jobs: status, rollback, backups, new apps (./ops help)
templates/app/              what ./ops new-app starts from
bootstrap.sh                installs Flux on a new cluster, which then applies the rest
kustomization.yaml          every manifest, for CI and re-applies
renovate.json               keeps charts, images, the Bitwarden CLI, Postgres and k3s up to date
```

## Applying changes

Push to `main`. Flux applies it within a few minutes, chart upgrades included, and reverts changes made by hand with `kubectl`. `flux get kustomizations` shows what is applied and what failed; failures also go to Discord ([04-flux.md](docs/04-flux.md)).

On an empty cluster, first create the secrets that can't come from Vaultwarden: `cloudflared/tunnel-token` and `external-secrets/bitwarden-cli` (see [01-kubernetes.md](docs/01-kubernetes.md), 4.3 and 7.1), and Flux's deploy key ([04-flux.md](docs/04-flux.md), section 2). Also create the Vaultwarden items and outside accounts listed in [02-platform-services.md](docs/02-platform-services.md), section 1. Then run `./bootstrap.sh`. Every other secret is synced from Vaultwarden by External Secrets.

## Everyday jobs

`./ops status` shows what is broken, paused or alerting, and how old the backups are. `./ops help` lists the rest: rolling an app back, backing up now, testing a restore, adding an app.

## Conventions

- **Secrets** never go in git. Each one is an `ExternalSecret` that names its Vaultwarden item in a comment.
- **Versions** are always pinned: chart versions in each `helmrelease.yaml`, image tags or digests in manifests. Renovate opens the bump PRs.
- **NetworkPolicies:** each platform namespace denies ingress by default and allows only what it serves ([02](docs/02-platform-services.md), section 6).
- **Public hostnames:** cloudflared runs only in the cluster (never as a service on the node), and the tunnel routes every hostname to Traefik, which picks the app by Ingress `host:`. The zone's `*.adrieng.ch` record points at this tunnel, so a new app only needs its Ingress. A specific DNS record overrides the wildcard: names served elsewhere (other tunnels, `docs` on GitHub Pages) have their own ([01](docs/01-kubernetes.md), 4.2).
- **Pod Security:** every namespace enforces `restricted` (non-root, no privileges, `seccompProfile: RuntimeDefault`, capabilities dropped), except `tailscale`, `system-upgrade` and `node-exporter`, which need host access. A new app's pods must meet it, or the namespace refuses them: `kubectl get events -n <ns> --field-selector reason=FailedCreate` says why.
- **Tailnet-only access** goes through the Tailscale operator with a `tag:k8s-*` tag, never a NodePort or a public hostname.
- **CI** (`.github/workflows/validate.yaml`) builds every kustomization, validates it with kubeconform, checks that every app is registered everywhere (`./ops check`), refuses k3s downgrades or skipped minors in `plan.yaml`, and runs shellcheck on the scripts. It never deploys: Flux does.
