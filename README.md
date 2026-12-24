# infra

Everything that runs on `kube-01`, a single-node k3s cluster: the guides to build it, the shared platform components, and how the apps run on it. App repos hold code and build images. Flux deploys `cube-db` from `apps/` here; WCA and LauzHack still deploy from their own repos with GitHub Actions.

```
docs/                       build guides, read in order
  00-server-from-scratch    VPS → hardened SSH over Tailscale
  01-kubernetes             k3s, Cloudflare Tunnel, Vaultwarden-backed External Secrets
  02-platform-services      Tailscale operator, shared Postgres, monitoring, upgrades
  03-backup-restore         what is backed up, and every restore procedure
  04-flux                   how apps deploy from this repo
platform/<component>/       one folder per shared component (manifests + Helm values)
apps/<app>/                 the app's manifests (cube-db), or its deploy account (wca, lauzhack)
clusters/kube-01/           Flux: its controllers and what it syncs
node/k3s-backup/            systemd timer on the node: encrypted k3s datastore backup to R2
bootstrap.sh                installs/re-applies everything, in order, with pinned chart versions
kustomization.yaml          every manifest, for CI and re-applies
renovate.json               keeps charts, images, the Bitwarden CLI, Postgres and k3s up to date
```

## Applying changes

```bash
ssh kube-01                               # opens the API tunnel (LocalForward 6443)
./bootstrap.sh                            # everything, in order; safe to re-run
./bootstrap.sh databases monitoring       # or only some steps
kubectl apply -k platform/<component>     # a manifest-only change
```

`bootstrap.sh` steps, in order: `traefik crds cert-manager external-secrets cloudflared tailscale cnpg databases monitoring system-upgrade flux apps`.

On an empty cluster, first create the two secrets that can't come from Vaultwarden: `cloudflared/tunnel-token` and `external-secrets/bitwarden-cli` (see [01-kubernetes.md](docs/01-kubernetes.md), 4.3 and 7.1). Also create the Vaultwarden items and outside accounts listed in [02-platform-services.md](docs/02-platform-services.md), section 1. Every other secret is synced from Vaultwarden by External Secrets.

## Conventions

- **Secrets** never go in git. Each one is an `ExternalSecret` that names its Vaultwarden item in a comment.
- **Versions** are always pinned: chart versions in `bootstrap.sh`, image tags or digests in manifests. Renovate opens the bump PRs.
- **NetworkPolicies:** each platform namespace denies ingress by default and allows only what it serves ([02](docs/02-platform-services.md), section 6).
- **Public hostnames:** cloudflared runs only in the cluster (never as a service on the node), and the tunnel routes every hostname to Traefik, which picks the app by Ingress `host:`. Other tunnels share `adrieng.ch`, so each app needs its own proxied CNAME to this tunnel ([01](docs/01-kubernetes.md), 4.2).
- **Tailnet-only access** goes through the Tailscale operator with a `tag:k8s-*` tag, never a NodePort or a public hostname.
- **CI** (`.github/workflows/validate.yaml`) builds every kustomization, validates it with kubeconform, and runs shellcheck on the scripts. It never deploys: Flux applies `clusters/` and the apps it manages, and `platform/` stays a manual `bootstrap.sh` run.
