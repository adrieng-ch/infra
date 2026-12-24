#!/usr/bin/env bash
# Installs, or re-applies, everything this repo manages, in dependency order.
# Safe to re-run: every step is a `helm upgrade --install` or `kubectl apply`.
#
#   ./bootstrap.sh              all steps
#   ./bootstrap.sh monitoring   only the named steps (see STEPS below)
#
# Needs kubectl pointed at the cluster (ssh kube-01 opens the API tunnel) and
# helm 3. The two hand-made secrets (docs/01-kubernetes.md, 4.3 and 7.1) must
# exist first; the script stops and says so if they don't.
set -euo pipefail
cd "$(dirname "$0")"

# Chart versions. Renovate bumps these through the `# renovate:` comments.
# renovate: datasource=helm depName=prometheus-operator-crds registryUrl=https://prometheus-community.github.io/helm-charts
PROMETHEUS_OPERATOR_CRDS_VERSION=32.0.2
# renovate: datasource=helm depName=cert-manager registryUrl=https://charts.jetstack.io
CERT_MANAGER_VERSION=v1.21.3
# renovate: datasource=helm depName=external-secrets registryUrl=https://charts.external-secrets.io
EXTERNAL_SECRETS_VERSION=2.14.0
# renovate: datasource=helm depName=tailscale-operator registryUrl=https://pkgs.tailscale.com/helmcharts
TAILSCALE_OPERATOR_VERSION=1.104.2
# renovate: datasource=helm depName=cloudnative-pg registryUrl=https://cloudnative-pg.github.io/charts
CNPG_VERSION=0.29.1
# renovate: datasource=helm depName=plugin-barman-cloud registryUrl=https://cloudnative-pg.github.io/charts
BARMAN_CLOUD_VERSION=0.8.1
# renovate: datasource=helm depName=kube-prometheus-stack registryUrl=https://prometheus-community.github.io/helm-charts
KUBE_PROMETHEUS_STACK_VERSION=92.13.1

STEPS=(traefik crds cert-manager external-secrets cloudflared tailscale cnpg databases monitoring system-upgrade flux apps)

step() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
die() { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit 1; }

chart() { # chart <release> <namespace> <repo>/<chart> <repo-url> <version> [values-file]
  local release=$1 ns=$2 ref=$3 url=$4 version=$5 values=${6:-}
  helm repo add "${ref%%/*}" "$url" --force-update >/dev/null
  helm upgrade --install "$release" "$ref" --namespace "$ns" --version "$version" \
    ${values:+--values "$values"} --wait --timeout 10m
}

require_secret() { # require_secret <namespace> <name> <where the docs explain it>
  kubectl -n "$1" get secret "$2" >/dev/null 2>&1 ||
    die "Secret $1/$2 is created by hand and doesn't exist yet: see $3"
}

wait_externalsecret() { # wait_externalsecret <namespace> <name>
  kubectl -n "$1" wait --for=condition=Ready "externalsecret/$2" --timeout=3m ||
    die "ExternalSecret $1/$2 didn't sync: is its Vaultwarden item there? kubectl -n $1 describe externalsecret $2"
}

do_traefik() {
  kubectl apply -k platform/traefik
}

do_crds() {
  # ServiceMonitor/PodMonitor/PrometheusRule CRDs before anything that creates them.
  kubectl apply -f platform/monitoring/namespace.yaml
  chart prometheus-operator-crds monitoring prometheus-community/prometheus-operator-crds \
    https://prometheus-community.github.io/helm-charts "$PROMETHEUS_OPERATOR_CRDS_VERSION"
}

do_cert-manager() {
  kubectl apply -k platform/cert-manager
  chart cert-manager cert-manager jetstack/cert-manager https://charts.jetstack.io \
    "$CERT_MANAGER_VERSION" platform/cert-manager/values.yaml
}

do_external-secrets() {
  kubectl apply -f platform/external-secrets/namespace.yaml
  chart external-secrets external-secrets external-secrets/external-secrets \
    https://charts.external-secrets.io "$EXTERNAL_SECRETS_VERSION" platform/external-secrets/values.yaml
  require_secret external-secrets bitwarden-cli "docs/01-kubernetes.md, step 7.1"
  kubectl apply -k platform/external-secrets
  kubectl -n external-secrets rollout status deploy/bitwarden-cli --timeout=5m
  kubectl wait --for=condition=Ready clustersecretstore --all --timeout=3m
}

do_cloudflared() {
  kubectl apply -f platform/cloudflared/namespace.yaml
  require_secret cloudflared tunnel-token "docs/01-kubernetes.md, step 4.3"
  kubectl apply -k platform/cloudflared
  kubectl -n cloudflared rollout status deploy/cloudflared --timeout=3m
}

do_tailscale() {
  kubectl apply -k platform/tailscale-operator
  wait_externalsecret tailscale operator-oauth
  chart tailscale-operator tailscale tailscale/tailscale-operator https://pkgs.tailscale.com/helmcharts \
    "$TAILSCALE_OPERATOR_VERSION" platform/tailscale-operator/values.yaml
}

do_cnpg() {
  kubectl apply -k platform/cnpg
  chart cnpg cnpg-system cnpg/cloudnative-pg https://cloudnative-pg.github.io/charts \
    "$CNPG_VERSION" platform/cnpg/values.yaml
  chart barman-cloud cnpg-system cnpg/plugin-barman-cloud https://cloudnative-pg.github.io/charts \
    "$BARMAN_CLOUD_VERSION" platform/cnpg/barman-cloud-values.yaml
}

do_databases() {
  if grep -q '<R2_ACCOUNT_ID>' platform/databases/object-store.yaml; then
    die "set the R2 endpoint in platform/databases/object-store.yaml first"
  fi
  kubectl apply -k platform/databases
  wait_externalsecret databases r2-postgres-backup
  kubectl -n databases wait --for=condition=Ready cluster/db-postgres --timeout=10m
}

do_monitoring() {
  kubectl apply -k platform/monitoring
  wait_externalsecret monitoring alertmanager-notifiers
  wait_externalsecret monitoring grafana-admin
  chart kube-prometheus-stack monitoring prometheus-community/kube-prometheus-stack \
    https://prometheus-community.github.io/helm-charts "$KUBE_PROMETHEUS_STACK_VERSION" \
    platform/monitoring/values.yaml
}

do_system-upgrade() {
  local node plan
  node=$(kubectl get nodes -o jsonpath='{.items[0].status.nodeInfo.kubeletVersion}')
  plan=$(awk '$1 == "version:" { print $2 }' platform/system-upgrade/plan.yaml)
  # A Plan older than the node would downgrade k3s; skipping a minor is unsupported.
  if [[ $(printf '%s\n%s\n' "$node" "$plan" | sort -V | head -n1) != "$node" ]]; then
    die "plan.yaml version $plan is older than the node ($node): set it to $node or newer"
  fi
  if (($(cut -d. -f2 <<<"$plan") > $(cut -d. -f2 <<<"$node") + 1)); then
    die "plan.yaml version $plan skips a minor version from $node: upgrade one minor at a time"
  fi
  kubectl apply -k platform/system-upgrade
}

do_flux() {
  # The controllers and their CRDs first; clusters/kube-01 then adds what to sync.
  kubectl apply --server-side --force-conflicts -k clusters/kube-01/flux-system
  kubectl -n flux-system wait --for=condition=Available deploy --all --timeout=5m
  require_secret flux-system flux-system "docs/04-flux.md, section 2"
  kubectl apply --server-side --force-conflicts -k clusters/kube-01
}

do_apps() {
  # Deploy accounts of the apps that still deploy from GitHub Actions; Flux applies
  # the others. The namespaces come from the app repos (k8s/base/namespace.yaml there).
  local dir ns
  for ns in wca lauzhack; do
    dir=apps/$ns
    if kubectl get namespace "$ns" >/dev/null 2>&1; then
      kubectl apply -k "$dir"
    else
      printf 'skipping %s: namespace %s not created yet (apply it from the app repo)\n' "$dir" "$ns"
    fi
  done
}

kubectl get nodes >/dev/null 2>&1 ||
  die "can't reach the cluster: open the tunnel with 'ssh kube-01' and check KUBECONFIG"
printf 'context: %s\n' "$(kubectl config current-context)"

selected=("$@")
((${#selected[@]})) || selected=("${STEPS[@]}")
for s in "${selected[@]}"; do
  [[ " ${STEPS[*]} " == *" $s "* ]] || die "unknown step '$s' (steps: ${STEPS[*]})"
done
for s in "${selected[@]}"; do
  step "$s"
  "do_$s"
done
step "done"
