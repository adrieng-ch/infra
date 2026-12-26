# Backups and restores

_As of 2026-12-24_

This guide covers what is backed up, where it goes, and the exact steps for each restore. Read the restore you would need before you need it, and test the Postgres one once (section 4).

## 1. What is backed up

| What                         | How                                                 | Where                          | Kept    | Restores                          |
| ---------------------------- | --------------------------------------------------- | ------------------------------ | ------- | --------------------------------- |
| Manifests, Helm values       | git                                                 | GitHub                         | forever | `./bootstrap.sh`                  |
| App secrets                  | Vaultwarden (hosted) + your encrypted exports       | `vault.vaultwarden.uk`, laptop | -       | ESO re-syncs them                 |
| Postgres (all app databases) | Barman Cloud plugin: WAL continuously, base nightly | R2 `kube-01-postgres`          | 30 days | any point in time, up to ~5 min ago (section 3) |
| k3s datastore + keys         | `node/k3s-backup` timer, age-encrypted              | R2 `kube-01-k3s`               | 30 days | the cluster's objects (section 5) |
| Signage volume (`signage-data`) | same archive as the k3s datastore               | R2 `kube-01-k3s`               | 30 days | state and uploads (section 5.1)   |
| The two bootstrap secrets    | break-glass kit                                     | personal vault + offline copy  | -       | `kubectl create secret`           |

Not backed up: Prometheus history (7 days, rebuilt from scratch) and the cloudflared and Tailscale state (both re-register on their own).

## 2. Which restore do I need?

- **One app's data is wrong** (bad migration, deleted rows): restore Postgres to a point in time, into a **separate** cluster, and copy the data back (section 3.2).
- **The Postgres volume is gone or corrupt, but the node is fine**: restore `db-postgres` in place (section 3.1).
- **The node is gone** (new VPS): rebuild from git with `bootstrap.sh` and Flux, then restore Postgres (section 6). You don't need the k3s backup for this.
- **The k3s datastore is broken, but the disk is fine** (for example a bad apply that deleted objects, or a corrupt `state.db`): restore the k3s datastore (section 5).

## 3. Restore Postgres

Base backups and WAL for `db-postgres` sit in R2 under `s3://kube-01-postgres/db-postgres/`. The folder name comes from the cluster name, which the Barman plugin uses as its default `serverName`. A restored cluster must archive to a **new** folder, because CNPG refuses to write into a folder that already holds another cluster's WAL. That is why each restore below sets a new `serverName` for archiving.

**3.1 In place: replace db-postgres**

Do this when the data on the node is lost. Recovering into a fresh volume is the only way to restore a CNPG cluster, so the old cluster object has to go first.

Pause Flux before anything else. Otherwise it re-applies `main` within 10 minutes: it would recreate the deleted cluster empty, or undo your recovery settings.

```bash
flux suspend kustomization databases
kubectl -n databases delete cluster db-postgres      # deletes the instance and its volume
```

Edit `platform/databases/postgres-cluster.yaml`: add `bootstrap` and `externalClusters`, and give the archiving plugin a new `serverName`.

```yaml
spec:
  bootstrap:
    recovery:
      source: origin
      # Omit recoveryTarget for "as late as possible". For a point in time:
      # recoveryTarget:
      #   targetTime: "2026-10-26 14:30:00+00"
  externalClusters:
    - name: origin
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters:
          barmanObjectName: r2-postgres
          serverName: db-postgres # the folder to restore from
  plugins:
    - name: barman-cloud.cloudnative-pg.io
      isWALArchiver: true
      parameters:
        barmanObjectName: r2-postgres
        serverName: db-postgres-r1 # new folder for the restored cluster's WAL
```

```bash
kubectl apply -k platform/databases
kubectl -n databases get cluster db-postgres -w      # "Cluster in healthy state" after a few minutes
kubectl -n databases logs -l cnpg.io/cluster=db-postgres --tail=50 | grep -i recover
```

Take a base backup in the new folder right away, rather than waiting for the nightly one. Until one exists, the new folder has WAL but nothing to replay it onto:

```bash
kubectl apply -f - <<'EOF'
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata: { name: db-postgres-after-restore, namespace: databases }
spec:
  cluster: { name: db-postgres }
  method: plugin
  pluginConfiguration: { name: barman-cloud.cloudnative-pg.io }
EOF
kubectl -n databases get backup db-postgres-after-restore -w     # PHASE completed
```

Commit the change and push it to `main`, then let Flux take over again. Resume only after the push, or Flux applies the old manifest:

```bash
flux resume kustomization databases
```

Leave `bootstrap` in place: it only acts when a cluster is created. Next time, use `serverName: db-postgres-r1` as the source and `db-postgres-r2` for archiving.

App passwords keep working: the roles and databases come back with the data, and CNPG re-applies each role's password from its Secret.

**3.2 Side by side: restore a copy**

Do this to recover part of the data without touching the running database. Apply a throwaway cluster that recovers from the same backups and archives nowhere:

```yaml
# db-restore.yaml (don't commit)
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: db-restore
  namespace: databases
spec:
  instances: 1
  imageName: ghcr.io/cloudnative-pg/postgresql:18.6 # same as postgres-cluster.yaml
  storage: { storageClass: local-path, size: 10Gi }
  bootstrap:
    recovery:
      source: origin
      recoveryTarget:
        targetTime: "2026-10-26 14:30:00+00"
  externalClusters:
    - name: origin
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters:
          barmanObjectName: r2-postgres
          serverName: db-postgres
```

```bash
kubectl apply -f db-restore.yaml
kubectl -n databases wait --for=condition=Ready cluster/db-restore --timeout=15m
# dump the table you need from the copy and load it into the live database
kubectl -n databases exec db-restore-1 -c postgres -- pg_dump -d wca -t <table> --data-only > rows.sql
kubectl -n databases exec -i db-postgres-1 -c postgres -- psql -d wca < rows.sql
kubectl delete -f db-restore.yaml
```

The node needs enough free disk for a second copy of the database while this runs.

## 4. Test the Postgres restore

A backup you have never restored is a hope, not a backup. Run section 3.2 once now, and again after any change to the backup setup, without a `recoveryTarget`:

```bash
kubectl apply -f db-restore.yaml
kubectl -n databases wait --for=condition=Ready cluster/db-restore --timeout=15m
kubectl -n databases exec db-restore-1 -c postgres -- psql -d wca -c '\dt'      # your tables
kubectl -n databases exec db-restore-1 -c postgres -- psql -d wca -c 'select count(*) from <a busy table>'
kubectl delete -f db-restore.yaml
```

The row counts should match the live database as of a few minutes ago. Writes from the last few minutes may be missing: WAL reaches R2 when a segment fills or after `archive_timeout` (5 minutes), so that is how far behind a restore can be.

Last tested: 2026-12-24, full restore from R2 in about a minute; every row up to the last archived segment was there.

## 5. Restore the k3s datastore

The archive holds `state.db` (every Kubernetes object, including Secrets encrypted at rest), `token`, `cred/` (the encryption key) and `config.yaml`. It also holds `signage-data/`, the signage app's volume (section 5.1). It holds no other volume data: Postgres comes back from its own backups.

On your laptop, download and decrypt the archive:

```bash
rclone ls r2:kube-01-k3s                 # pick the newest, or the last good night
rclone copy r2:kube-01-k3s/kube-01-<timestamp>.tar.gz.age .
mkdir restore && age -d -i k3s-backup.agekey kube-01-<timestamp>.tar.gz.age | tar -xzf - -C restore
scp -r restore kube-01:/tmp/k3s-restore
```

On the server, install the same k3s version first if this is a new machine (`INSTALL_K3S_VERSION=<version>` with the install command from 01, section 2). Then swap the datastore:

```bash
S=/var/lib/rancher/k3s/server
sudo systemctl stop k3s
sudo install -m 600 /tmp/k3s-restore/config.yaml /etc/rancher/k3s/config.yaml
sudo mv $S/db $S/db.broken               # keep it until the restore works
sudo install -d -m 700 $S/db
sudo install -m 600 /tmp/k3s-restore/state.db $S/db/state.db
sudo install -m 600 /tmp/k3s-restore/token $S/token
sudo rm -rf $S/cred && sudo cp -a /tmp/k3s-restore/cred $S/cred
sudo systemctl start k3s
sudo k3s kubectl get nodes
sudo k3s kubectl get pods -A             # workloads come back as of the backup
sudo rm -rf /tmp/k3s-restore
```

Objects created after the backup are gone. Flux re-applies everything in git on top within minutes; `flux reconcile kustomization flux-system --with-source` does it now.

### 5.1 Restore the signage volume

Decrypt an archive as above, then copy `signage-data/` over the volume while the app is stopped. Flux is paused meanwhile, or it would start the app again halfway through.

```bash
# on your laptop
flux suspend kustomization lauzhack
kubectl -n lauzhack scale deploy/signage --replicas=0
kubectl -n lauzhack wait --for=delete pod -l app=signage --timeout=2m

# on the server
V=$(sudo sh -c 'ls -d /var/lib/rancher/k3s/storage/*_lauzhack_signage-data')
sudo find "$V" -mindepth 1 -delete && sudo cp -a /tmp/k3s-restore/signage-data/. "$V/"

# on your laptop
kubectl -n lauzhack scale deploy/signage --replicas=1
flux resume kustomization lauzhack
```

On a new node, wait until Flux has created the (empty) volume and the pod is running first.

## 6. The node is gone

1. **New server:** follow [00-server-from-scratch.md](00-server-from-scratch.md) and [01-kubernetes.md](01-kubernetes.md) sections 1 and 2. Use the same hostname, so the tailnet name and the `tls-san` entries stay valid.
2. **The two manual secrets**, from the break-glass kit: `cloudflared/tunnel-token` (01, 4.3) and `external-secrets/bitwarden-cli` (01, 7.1).
3. **Postgres:** add the `bootstrap.recovery` block from 3.1 to `postgres-cluster.yaml` and push it to `main` **before** bootstrapping (Flux applies what is on GitHub, not your local copy), so the new cluster is created from the backups instead of empty.
4. **`./bootstrap.sh`**. It needs the new cluster's deploy key first ([04-flux.md](04-flux.md), section 2). Flux then brings up the platform in order and deploys every app from `apps/`; follow it with `flux get kustomizations --watch`.
5. **Node backups:** reinstall the k3s backup timer (`node/k3s-backup/README.md`).
6. **Signage:** restore its volume from the newest k3s archive (5.1).

The new node joins the tailnet as a new device. Delete the old `kube-01` entry in the Tailscale admin console first, so the new one gets the same name.
