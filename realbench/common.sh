#!/usr/bin/env bash
# Shared by setup, policy and teardown. All host-side mutations run under kb-lock.
set -euo pipefail
umask 077
BENCH=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname "$BENCH")
STATE="$HOME/kthena-bench/work/kb-real"
CLUSTER=kb-real
NODE=kb-real-control-plane
NS=kb-real
NETWORK=kb-real-net
OWNER_LABEL=io.kthena.realbench.owner
export PATH="$HOME/kthena-bench/bin:$PATH"
export KUBECONFIG="$STATE/kb-kubeconfig" HELM_DRIVER=configmap
export KIND_EXPERIMENTAL_PROVIDER=docker KIND_EXPERIMENTAL_DOCKER_NETWORK="$NETWORK"

log() { printf '[%s] %s\n' "$(date -u +%FT%TZ)" "$*" >&2; }
die() { log "$*"; exit 1; }
k() { kubectl --kubeconfig "$KUBECONFIG" --context "kind-$CLUSTER" -n "$NS" "$@"; }

lock_state() {
  mkdir -p "$STATE"
  exec 9>"$STATE/kb-lock"
  flock -n 9 || die "Another kb-real setup, policy switch, probe or teardown is running"
}

# Kind discovers deletion targets by cluster label and can deduplicate same-name
# networks. Check the complete set before allowing it to operate on a shared host.
inspect_ownership() {
  local owner actual members attached running
  owner=$(cat "$STATE/kb-owner")
  [[ -n $owner ]] || die "Empty kb-real ownership record in $STATE"
  network_id=$(docker network ls --no-trunc --filter "name=^${NETWORK}$" --format '{{.ID}}')
  [[ $network_id != *$'\n'* ]] || die "Duplicate Docker networks named $NETWORK"
  if [[ -n $network_id ]]; then
    actual=$(docker network inspect -f "{{index .Labels \"$OWNER_LABEL\"}}" "$network_id")
    [[ $actual == "$owner" ]] || die "Docker network $NETWORK belongs to another owner"
  fi
  members=$(docker ps -a --filter "label=io.x-k8s.kind.cluster=$CLUSTER" --format '{{.Names}}')
  node_id=
  if [[ -z $members ]]; then
    if docker container inspect "$NODE" >/dev/null 2>&1; then die "Container name $NODE is occupied"; fi
    return
  fi
  [[ $members == "$NODE" && -n $network_id ]] || die "Foreign or unexpected nodes labelled for $CLUSTER"
  node_id=$(docker container inspect -f '{{.Id}}' "$NODE")
  attached=$(docker container inspect -f "{{with index .NetworkSettings.Networks \"$NETWORK\"}}{{.NetworkID}}{{end}}" "$NODE")
  running=$(docker container inspect -f '{{.State.Running}}' "$NODE")
  if [[ -f $STATE/kb-node-id ]]; then
    [[ $node_id == "$(cat "$STATE/kb-node-id")" ]] || die "$NODE was replaced outside this harness"
    # A stopped container can have an empty NetworkID until Docker starts it.
    [[ $running == false && -z $attached ]] && return 0
  else
    [[ -f $STATE/kb-creating ]] || die "Missing ownership record for $NODE"
  fi
  [[ $attached == "$network_id" ]] || die "$NODE is outside the owned network"
}

valid_policy() {
  case "$1" in kvcache-aware|prefix-cache|least-request|least-latency|random) return 0 ;; *) return 1 ;; esac
}

apply_policy() {
  local policy=$1 block=$2 mode=$3 source_file config patch checksum running previous
  valid_policy "$policy" || die "Unknown policy $policy"
  source_file="$ROOT/.ref/plugins/router-config-$policy.yaml"
  if [[ $policy == prefix-cache ]]; then source_file="$BENCH/manifests/prefix-cache.yaml"; fi
  # Extract data only. The reference ConfigMaps carry the upstream namespace.
  config=$(kubectl --kubeconfig "$KUBECONFIG" --context "kind-$CLUSTER" create --dry-run=client \
    --validate=false -f "$source_file" -o 'jsonpath={.data.routerConfiguration}')
  if [[ $policy == kvcache-aware ]]; then
    [[ $config == *'blockSizeToHash: 16'* ]] || die "Missing KV block size in $source_file"
    config=${config/'blockSizeToHash: 16'/"blockSizeToHash: $block"}
  fi
  log "Configuring router for $policy ($block-token vLLM blocks)"
  previous=$(k get cm kthena-router-config -o 'jsonpath={.data.routerConfiguration}')
  checksum=$(printf '%s' "$config" | sha256sum | cut -d' ' -f1)
  patch=$(python3 - "$policy" "$config" "$block" <<'PY'
import json, sys
policy, config, block = sys.argv[1:]
print(json.dumps({"metadata": {"annotations": {"kb-policy": policy, "kb-block-size": block}},
                  "data": {"routerConfiguration": config}}))
PY
  )
  k patch cm kthena-router-config --type merge -p "$patch"
  running=$(k get deploy kthena-router -o 'jsonpath={.spec.template.metadata.annotations.kb-config-sha256}')
  if [[ $running != "$checksum" ]]; then
    # The chart mounts the ConfigMap via subPath. Changing the template starts a fresh router.
    k patch deployment kthena-router --type merge \
      -p "{\"spec\":{\"template\":{\"metadata\":{\"annotations\":{\"kb-config-sha256\":\"$checksum\"}}}}}"
  elif [[ $mode == restart || $previous != "$config" ]]; then
    k rollout restart deployment/kthena-router
  fi
  k rollout status deployment/kthena-router --timeout=6m
}
