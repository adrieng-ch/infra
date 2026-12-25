#!/usr/bin/env bash
# Nightly backup of the k3s datastore, the keys needed to restore it and the
# signage volume, encrypted
# with age and uploaded to R2. Installed by node/k3s-backup/README.md; restore
# steps are in docs/03-backup-restore.md.
#
# The archive holds the encryption key for Secrets at rest (server/cred), so it
# is encrypted to a public key whose private half lives only in your break-glass
# kit, never on the server.
set -euo pipefail

# shellcheck source=/dev/null
. /etc/k3s-backup/env # AGE_RECIPIENT, R2_* and HEALTHCHECKS_URL, see env.example

SERVER_DIR=/var/lib/rancher/k3s/server
WORK_DIR=/var/lib/k3s-backup
NAME="$(hostname)-$(date -u +%Y%m%dT%H%M%SZ).tar.gz.age"

ping_hc() { curl -fsS -m 10 --retry 3 -o /dev/null "${HEALTHCHECKS_URL}$1" || true; }
trap 'ping_hc /fail' ERR
ping_hc /start

rm -rf "$WORK_DIR/stage"
install -d -m 700 "$WORK_DIR/stage"

if [[ -f $SERVER_DIR/db/state.db ]]; then
  # Default single-server datastore (sqlite through kine). .backup gives a
  # consistent copy while k3s keeps writing.
  sqlite3 "$SERVER_DIR/db/state.db" ".backup '$WORK_DIR/stage/state.db'"
elif [[ -d $SERVER_DIR/db/etcd ]]; then
  k3s etcd-snapshot save --name backup --dir "$WORK_DIR/stage"
else
  echo "no k3s datastore found under $SERVER_DIR/db" >&2
  exit 1
fi
cp -a "$SERVER_DIR/token" "$SERVER_DIR/cred" "$WORK_DIR/stage/"
cp -a /etc/rancher/k3s/config.yaml "$WORK_DIR/stage/"

# The signage app's volume (state, uploads): unlike Postgres it has no backup of
# its own. local-path keeps it under storage/. Fail loudly if it isn't found.
shopt -s nullglob
volumes=(/var/lib/rancher/k3s/storage/*_lauzhack_signage-data)
((${#volumes[@]} == 1)) || { echo "expected 1 signage-data volume, found ${#volumes[@]}" >&2; exit 1; }
cp -a "${volumes[0]}" "$WORK_DIR/stage/signage-data"

tar -C "$WORK_DIR/stage" -czf - . | age -r "$AGE_RECIPIENT" >"$WORK_DIR/$NAME"
rm -rf "$WORK_DIR/stage"

export RCLONE_CONFIG_R2_TYPE=s3 RCLONE_CONFIG_R2_PROVIDER=Cloudflare
export RCLONE_CONFIG_R2_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID"
export RCLONE_CONFIG_R2_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY"
export RCLONE_CONFIG_R2_ENDPOINT="https://$R2_ACCOUNT_ID.r2.cloudflarestorage.com"
export RCLONE_CONFIG_R2_NO_CHECK_BUCKET=true

rclone copyto "$WORK_DIR/$NAME" "r2:$R2_BUCKET/$NAME"
rm -f "$WORK_DIR/$NAME"
# Keep 30 days.
rclone delete --min-age 30d "r2:$R2_BUCKET/"

ping_hc ""
