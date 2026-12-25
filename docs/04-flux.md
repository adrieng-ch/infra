# Flux: deploying apps from this repo

_As of 2026-12-25_

Flux runs in the cluster, watches the `main` branch of this repo and applies what it says. It manages itself, the platform (`platform/`, Helm charts included) and every app (`cube-db`, `wca`, `lauzhack`).

## 1. How a deploy works

1. A push to an app repo builds an image tagged `<run number>-<commit>` and pushes it to GHCR.
2. GitHub tells Flux about the new image (section 5), Flux scans GHCR and commits the newest tag to the line marked `$imagepolicy` in the app's manifest here.
3. GitHub tells Flux about that commit; Flux applies it and waits for the rollout. The commit gets a green or red check on GitHub per Kustomization.

From push to running is the CI build plus about a minute. If a webhook is lost, Flux's own polling catches up: GHCR every 2 minutes, tag commits every 5, this repo every minute.

App repos need no cluster login. Because Flux commits here too, run `git pull` before you push.

| Path                                      | What it is                                                                             |
| ----------------------------------------- | -------------------------------------------------------------------------------------- |
| `clusters/kube-01/flux-system/`           | Flux's controllers, generated; Renovate updates them                                   |
| `clusters/kube-01/sync.yaml`              | this repo as the source, and the tag-committing job                                    |
| `clusters/kube-01/platform.yaml`          | one entry per platform component, in dependency order                                  |
| `clusters/kube-01/helm-repositories.yaml` | where the platform's Helm charts come from                                             |
| `clusters/kube-01/apps.yaml`              | one entry per app that Flux deploys                                                    |
| `clusters/kube-01/notifications.yaml`     | Flux errors to Discord, and commit statuses on GitHub                                  |
| `clusters/kube-01/webhooks.yaml`          | where GitHub notifies Flux of pushes and new images                                    |
| `platform/<component>/`                   | its manifests; a `helmrelease.yaml` pins its chart version, `values.yaml` its settings |
| `apps/<app>/`                             | the app's manifests                                                                    |

## 2. Install, or reinstall on a new cluster

Needs the [flux CLI](https://fluxcd.io/flux/installation/) and `gh`. Flux reads and writes this repo with a deploy key whose private half exists only in the cluster, so a new cluster gets a new key.

```bash
kubectl apply --server-side -k clusters/kube-01/flux-system
flux create secret git flux-system --url=ssh://git@github.com/adrieng-ch/infra
kubectl -n flux-system get secret flux-system -o jsonpath='{.data.identity\.pub}' | base64 -d > flux.pub
gh repo deploy-key add flux.pub --repo adrieng-ch/infra --title flux-kube-01 --allow-write && rm flux.pub
./bootstrap.sh
```

Delete the old cluster's key from the repo's settings.

## 3. Everyday use

```bash
flux get all                                   # state of everything, with errors
flux reconcile kustomization cube-db --with-source   # apply main now
flux logs --level=error
kubectl kustomize apps/cube-db | kubectl diff -f -   # what a change would do
```

- **Change a setting:** edit the manifest and push. Flux reverts changes made by hand with `kubectl`.
- **Roll back:** run `flux suspend image update apps` first, or Flux writes the newest tag again. This pauses new versions of every app. Then `git revert` the "Deploy new images" commit and push. Once a fixed image is built, run `flux resume image update apps`.
- **Pause Flux for one app** while you debug by hand: `flux suspend kustomization cube-db`, then `flux resume`.

A failed deploy shows in `flux get all`, and Flux posts every error (an apply or rollout that fails, GHCR or GitHub unreachable, a tag it can't commit) to the Alertmanager Discord channel (`clusters/kube-01/notifications.yaml`).

## 4. Adding an app

1. Set up its database ([02-platform-services.md](02-platform-services.md), 4.1).
2. Put its manifests in `apps/<app>/`, with an `images.yaml` like cube-db's and an `$imagepolicy` marker on each image line. Label its namespace `ghcr-pull: "true"`.
3. Make its CI push `<run number>-<commit>` tags, as cube-db's does.
4. Add it to `clusters/kube-01/apps.yaml`.

## 5. GitHub webhooks

GitHub notifies Flux at `https://flux.adrieng.ch/hook/<id>`, signed with the `flux-webhook` Vaultwarden item:

| Repo                                                                          | Events    | Makes Flux             |
| ----------------------------------------------------------------------------- | --------- | ---------------------- |
| `adrieng-ch/infra`                                                            | `push`    | pull this repo         |
| each app repo (`cube-db`, `cstimer`, `WCA-Announcements`, `LauzHack-Signage`) | `package` | scan GHCR for new tags |

For a new app, set up the hook on its repo (the Receiver in `clusters/kube-01/webhooks.yaml` already covers every ImageRepository) (also after changing the token):

```bash
url="https://flux.adrieng.ch$(kubectl -n flux-system get receiver github -o jsonpath='{.status.webhookPath}')"
token=$(kubectl -n flux-system get secret webhook-token -o jsonpath='{.data.token}' | base64 -d)
gh api repos/adrieng-ch/<repo>/hooks -f name=web -f 'events[]=package' \
  -f config[url]="$url" -f config[secret]="$token" -f config[content_type]=json
```

The repo's **Settings → Webhooks** page shows each delivery and Flux's answer. Commit statuses use a fine-grained token in the `flux-github-status` item (only "Commit statuses: Read and write" on this repo); when it expires the checks stop appearing, and deploys carry on.
