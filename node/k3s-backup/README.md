# k3s datastore backup

A systemd timer on `kube-01` that takes a consistent copy of the k3s datastore
every night, plus `server/token`, `server/cred/`, `config.yaml` and the
signage app's volume (`signage-data`, which has no other backup). It encrypts
the archive with [age](https://age-encryption.org) and uploads it to the R2
bucket `kube-01-k3s`. Postgres has its own backups (`platform/databases`), so
this only covers the Kubernetes objects and that one volume.

## Install

On your laptop, create the age key pair. The private key never goes on the server:

```bash
age-keygen -pq=false -o k3s-backup.agekey   # classic key: Debian's age can't use the post-quantum default of age ≥1.4
# store k3s-backup.agekey in your personal vault and the offline break-glass kit
```

In Cloudflare → R2, create the bucket `kube-01-k3s` and an API token with
**Object Read & Write** on that bucket only. Create a healthchecks.io check
with a 1-day period and a 2-hour grace time.

On the server:

```bash
sudo apt install -y age rclone sqlite3
sudo install -d -m 700 /etc/k3s-backup
sudoedit /etc/k3s-backup/env              # paste env.example and fill in the values
sudo chmod 600 /etc/k3s-backup/env
```

On your laptop, from the repo. Run it again after every change to the files here;
`./ops status` says when the node's copy differs:

```bash
./ops install-node-backup                 # installs the script and timer, runs a first backup
ssh kube-01 journalctl -u k3s-backup -n 20    # no errors; the healthchecks.io check turns green
```

Then check the backup exists and decrypts. This is the important part:

```bash
rclone ls r2:kube-01-k3s    # with the same RCLONE_CONFIG_R2_* variables, or the dashboard
age -d -i k3s-backup.agekey kube-01-....tar.gz.age | tar -tzf -
# ./state.db  ./token  ./cred/...  ./config.yaml  ./signage-data/...
```
