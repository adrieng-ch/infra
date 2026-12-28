#!/usr/bin/env bash
# Installs Flux on a new cluster; Flux then applies everything else in this repo,
# in order (clusters/kube-01/platform.yaml). Safe to re-run.
#
# Needs kubectl pointed at the cluster (https://kube-01.<tailnet>.ts.net:6443, over
# the tailnet). Before it, create the secrets that can't come from Vaultwarden:
# the two below (docs/01-kubernetes.md, 4.3 and 7.1) and Flux's deploy key
# (docs/04-flux.md, section 2). The script stops and says which one is missing.
set -euo pipefail
cd "$(dirname "$0")"

die() {
    printf '\033[31merror:\033[0m %s\n' "$*" >&2
    exit 1
}

require_secret() { # require_secret <namespace> <name> <where the docs explain it>
    kubectl -n "$1" get secret "$2" >/dev/null 2>&1 ||
        die "Secret $1/$2 is created by hand and doesn't exist yet: see $3"
}

kubectl get nodes >/dev/null 2>&1 ||
    die "can't reach the cluster: is this machine on the tailnet? check KUBECONFIG"
printf 'context: %s\n' "$(kubectl config current-context)"

# Their namespaces now, so the hand-made secrets have somewhere to go; Flux adopts them.
kubectl apply -f platform/cloudflared/namespace.yaml -f platform/external-secrets/namespace.yaml
require_secret cloudflared tunnel-token "docs/01-kubernetes.md, step 4.3"
require_secret external-secrets bitwarden-cli "docs/01-kubernetes.md, step 7.1"

# The controllers and their CRDs first; clusters/kube-01 then adds what to sync.
kubectl apply --server-side --force-conflicts -k clusters/kube-01/flux-system
kubectl -n flux-system wait --for=condition=Available deploy --all --timeout=5m
require_secret flux-system flux-system "docs/04-flux.md, section 2"
kubectl apply --server-side --force-conflicts -k clusters/kube-01

printf '\nFlux is installed. Follow the platform coming up with: flux get kustomizations --watch\n'
