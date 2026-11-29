#!/usr/bin/env bash
# shellcheck source=common.sh
source "$(dirname "$0")/common.sh"
replicas=${1-2}
[[ $# -le 1 && $replicas =~ ^[1-4]$ ]] || die "Usage: setup.sh [REPLICAS] (1 to 4, default 2)"
block=${KB_BLOCK_SIZE-16}
[[ $block == 16 || $block == 32 ]] || die "KB_BLOCK_SIZE must be 16 or 32"
hf_cache="$HOME/kthena-bench/work/hf"
[[ -d $hf_cache/hub/models--Qwen--Qwen3-0.6B || -d $hf_cache/models--Qwen--Qwen3-0.6B ]] ||
  die "Expected the cached Qwen/Qwen3-0.6B Hub repository under $hf_cache or $hf_cache/hub"
lock_state
if [[ ! -s $STATE/kb-owner ]]; then
  python3 -c 'import uuid; print(uuid.uuid4())' > "$STATE/kb-owner"
fi
inspect_ownership
owner=$(cat "$STATE/kb-owner")
if [[ -z $network_id ]]; then
  log "Creating private Docker network $NETWORK"
  docker network create --driver bridge --label "$OWNER_LABEL=$owner" "$NETWORK"
  inspect_ownership
fi
if [[ -z $node_id ]]; then
  log "Creating $CLUSTER with loopback ports 38080 through 38084"
  python3 - "$BENCH/kind.yaml" "$hf_cache" > "$STATE/kb-kind.yaml" <<'PY'
import json, sys
from pathlib import Path
template = Path(sys.argv[1]).read_text()
print(template.replace("~/kthena-bench/work/hf", json.dumps(sys.argv[2])), end="")
PY
  rm -f "$STATE/kb-node-id"
  touch "$STATE/kb-creating"
  kind create cluster --name "$CLUSTER" --config "$STATE/kb-kind.yaml" --kubeconfig "$KUBECONFIG" --wait 5m
  inspect_ownership
else
  log "Reusing $NODE"
  if [[ $(docker container inspect -f '{{.State.Running}}' "$NODE") == false ]]; then
    docker start "$NODE"
    inspect_ownership
  fi
  kind export kubeconfig --name "$CLUSTER" --kubeconfig "$KUBECONFIG"
fi
[[ -n $node_id ]] || die "Kind did not create $NODE"
printf '%s\n' "$node_id" > "$STATE/kb-node-id"
rm -f "$STATE/kb-creating"
k wait --for=condition=Ready "node/$NODE" --timeout=3m
cpu=$(k get node "$NODE" -o 'jsonpath={.status.allocatable.cpu}')
case "$cpu" in *m) millicpu=${cpu%m} ;; *) millicpu=$((1000 * cpu)) ;; esac
need=$((16250 * replicas + 2500))
(( millicpu >= need )) || die "$replicas replicas need ${need}m CPU plus system pods. $NODE has ${millicpu}m allocatable. Rerun with fewer replicas."

log "Building kthena-router for linux/amd64 with the repository Dockerfile"
build_tag="kb-kthena-router:build-$owner"
if docker image inspect "$build_tag" >/dev/null 2>&1; then
  [[ $(docker image inspect -f "{{index .Config.Labels \"$OWNER_LABEL\"}}" "$build_tag") == "$owner" ]] ||
    die "Image tag $build_tag belongs to another owner"
fi
docker build --platform linux/amd64 --build-arg TARGETOS=linux --build-arg TARGETARCH=amd64 \
  --label "$OWNER_LABEL=$owner" --tag "$build_tag" \
  -f "$ROOT/docker/Dockerfile.kthena-router" "$ROOT"
iid=$(docker image inspect -f '{{.Id}}' "$build_tag")
tag=${iid#sha256:}
[[ $tag =~ ^[a-f0-9]{64}$ ]] || die "Unexpected Docker image ID $iid"
image="kb-kthena-router:$tag"
if docker image inspect "$image" >/dev/null 2>&1; then
  [[ $(docker image inspect -f '{{.Id}}' "$image") == "$iid" ]] || die "Image tag $image is already in use"
else
  docker image tag "$iid" "$image"
fi
runtime_image=ghcr.io/volcano-sh/runtime:v1.1.0
if [[ ${KB_RUNTIME_FROM_SOURCE-0} == 1 ]]; then
  log "Building the runtime from $ROOT/python"
  rt_build="kb-kthena-runtime:build-$owner"
  docker build --platform linux/amd64 --label "$OWNER_LABEL=$owner" --tag "$rt_build" \
    --target runtime -f "$ROOT/python/Dockerfile" "$ROOT/python"
  rt_id=$(docker image inspect -f '{{.Id}}' "$rt_build")
  runtime_image="kb-kthena-runtime:${rt_id#sha256:}"
  docker image tag "$rt_id" "$runtime_image"
fi
images=("$image" vllm/vllm-openai-cpu:v0.34.0-x86_64 "$runtime_image" redis:7.4.2-alpine busybox:1.37.0)
for img in "${images[@]}"; do
  if ! docker image inspect "$img" >/dev/null 2>&1; then
    log "Pulling missing input image $img"
    docker pull --platform linux/amd64 "$img"
  fi
  log "Loading $img into $CLUSTER"
  if ! kind load docker-image --name "$CLUSTER" "$img"; then
    [[ $img != "$image" && $img != kb-kthena-runtime:* ]] || die "Kind could not import the locally built $img"
    # Docker's containerd store can lack blobs for other platforms in a registry manifest.
    log "Kind import failed. Pulling the registry image inside the owned node"
    docker exec "$NODE" crictl pull "$img"
  fi
done

log "Installing Redis and its router connection settings in $NS"
k create namespace "$NS" --dry-run=client -o yaml | k apply -f -
k apply -f "$BENCH/manifests/redis.yaml"
k rollout status deployment/kb-redis --timeout=3m
log "Applying the networking CRDs from the router source tree"
chart="$ROOT/charts/kthena"
k apply --server-side --force-conflicts -f "$chart/charts/networking/crds"
k wait --for=condition=Established --timeout=90s -f "$chart/charts/networking/crds"
policy=$(k get cm kthena-router-config --ignore-not-found -o 'jsonpath={.metadata.annotations.kb-policy}')
policy=${policy:-kvcache-aware}
valid_policy "$policy" || die "Unexpected installed policy $policy"
log "Installing the kb-router Helm release"
helm upgrade --install kb-router "$chart" --namespace "$NS" --kubeconfig "$KUBECONFIG" --kube-context "kind-$CLUSTER" \
  --skip-crds --server-side=false -f "$BENCH/manifests/router-values.yaml" --set-string "networking.kthenaRouter.image.tag=$tag"

log "Configuring the headless service, router NodePort and $replicas direct NodePorts"
k apply -f "$BENCH/manifests/services.yaml"
for ((i=0; i<4; i++)); do
  if (( i >= replicas )); then
    k delete service "kb-direct-$i" --ignore-not-found
    continue
  fi
  k apply -f - <<YAML
apiVersion: v1
kind: Service
metadata: {name: kb-direct-$i}
spec:
  type: NodePort
  selector: {statefulset.kubernetes.io/pod-name: kb-vllm-$i}
  ports: [{name: http, port: 8000, targetPort: http, nodePort: $((30081 + i))}]
YAML
done
log "Deploying $replicas vLLM engines with $block-token blocks and runtime sidecars"
old_block=$(k get sts kb-vllm --ignore-not-found -o 'jsonpath={.spec.template.metadata.labels.kb-block-size}')
if [[ -n $old_block && $old_block != "$block" ]]; then
  # A failed engine may never become Ready, blocking a StatefulSet rolling update.
  log "Stopping the old engines to change their KV block size from $old_block to $block"
  k scale sts/kb-vllm --replicas=0
  k wait --for=delete pod -l app=kb-vllm --timeout=5m
fi
sed "s#ghcr.io/volcano-sh/runtime:v1.1.0#$runtime_image#" "$BENCH/manifests/vllm.yaml" > "$STATE/kb-vllm.yaml"
k patch --local -f "$STATE/kb-vllm.yaml" --type merge \
  -p "{\"spec\":{\"replicas\":$replicas,\"template\":{\"metadata\":{\"labels\":{\"kb-block-size\":\"$block\"}}}}}" \
  -o yaml | k apply -f -
k apply -f "$BENCH/manifests/models.yaml"
apply_policy "$policy" "$block" setup
log "Waiting for vLLM /health and runtime /health"
if ! k rollout status sts/kb-vllm --timeout=20m; then
  k get pods -l app=kb-vllm -o wide
  k get events --field-selector reason=FailedScheduling
  k logs kb-vllm-0 -c kb-vllm --tail=40 || true
  k logs kb-vllm-0 -c kb-vllm --previous --tail=40 2>/dev/null || true
  die "Engine rollout failed. For 'No common block size for 16', see README, Unverified."
fi
log "Checking model discovery through each host port"
for ((port=38080; port<=38080+replicas; port++)); do
  found=false
  for ((attempt=0; attempt<30; attempt++)); do
    if curl --noproxy '*' -fsS --max-time 3 "http://127.0.0.1:$port/v1/models" | \
      python3 -c 'import json, sys; sys.exit(not any(m["id"] == "bench" for m in json.load(sys.stdin)["data"]))'; then
      found=true
      break
    fi
    sleep 1
  done
  [[ $found == true ]] || die "Model bench did not appear on port $port"
done
log "Ready. Router http://127.0.0.1:38080, policy $policy, replicas $replicas, block size $block, router $image, runtime $runtime_image"
