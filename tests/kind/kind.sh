#!/usr/bin/env bash
# Local kind cluster to test the hostel chart against two Loki and two Mimir
# endpoints. See README.md in this directory.
#
# Usage: tests/kind/kind.sh up | cluster | backends | hostel | workloads | verify | down
set -euo pipefail

NAME=hostel
CONTEXT="kind-$NAME"
# The version this setup was validated with. Override to test other versions.
NODE_IMAGE="${NODE_IMAGE:-kindest/node:v1.37.0}"
KIND_CONFIG="${KIND_CONFIG:-cluster.yaml}"

cd "$(dirname "${BASH_SOURCE[0]}")"

# Always name the context, so another current context is never touched.
k() { kubectl --context "$CONTEXT" "$@"; }

apply_configmap() { # namespace, name, directory
  k -n "$1" create configmap "$2" --from-file="$3" --dry-run=client -o yaml | k apply -f -
}

cluster() {
  if kind get clusters 2>/dev/null | grep -qx "$NAME"; then
    echo "kind cluster '$NAME' already exists"
  else
    kind create cluster --name "$NAME" --image "$NODE_IMAGE" --config "$KIND_CONFIG" --wait 180s
  fi
}

backends() {
  k apply -f backends.yaml
  apply_configmap backends grafana grafana
  k apply -f grafana.yaml
  k -n backends rollout status deployment --timeout=300s
}

hostel() {
  helm upgrade --install hostel ../../charts/hostel --kube-context "$CONTEXT" \
    --namespace hostel --create-namespace -f hostel-values.yaml --wait --timeout 5m "$@"
  # The operator creates the DaemonSets, so `helm --wait` does not cover them.
  for ds in hostel-daemon-collector hostel-logs-collector; do
    for _ in $(seq 60); do
      k -n hostel get daemonset "$ds" >/dev/null 2>&1 && break
      sleep 2
    done
    k -n hostel rollout status daemonset "$ds" --timeout=300s
  done
}

workloads() {
  local ns
  k apply -f workloads.yaml
  for ns in $(k get namespace -l hostel.test/probe=true -o name); do
    apply_configmap "${ns#namespace/}" probe probe
  done
  for ns in $(k get namespace -l hostel.test/probe=true -o name); do
    k -n "${ns#namespace/}" rollout status deployment probe --timeout=300s
  done
}

case "${1:-}" in
  up)
    cluster
    backends
    hostel
    workloads
    echo "Grafana: http://localhost:30300   Check routing: $0 verify"
    ;;
  hostel) shift; hostel "$@" ;;
  cluster | backends | workloads) "$1" ;;
  verify) shift; exec python3 verify.py "$@" ;;
  down) kind delete cluster --name "$NAME" ;;
  *) sed -n '2,6s/^# \{0,1\}//p' "${BASH_SOURCE[0]##*/}"; exit 1 ;;
esac
