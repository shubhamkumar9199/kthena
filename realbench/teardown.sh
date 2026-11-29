#!/usr/bin/env bash
# shellcheck source=common.sh
source "$(dirname "$0")/common.sh"
[[ $# == 0 ]] || die "Usage: teardown.sh"
lock_state
if [[ ! -f $STATE/kb-owner ]]; then log "No kb-real resources recorded in $STATE"; exit 0; fi
inspect_ownership
if [[ -n $node_id ]]; then
  log "Deleting the owned $CLUSTER cluster"
  kind delete cluster --name "$CLUSTER" --kubeconfig "$KUBECONFIG"
fi
if [[ -n $network_id ]]; then
  log "Removing the cluster's private network $NETWORK"
  docker network rm "$network_id"
fi
owner=$(cat "$STATE/kb-owner")
images=$(docker image ls --filter "label=$OWNER_LABEL=$owner" --format '{{.Repository}}:{{.Tag}}' | grep -E '^kb-kthena-(router|runtime):' || true)
while IFS= read -r image; do
  [[ -n $image ]] || continue
  log "Removing locally built $image"
  docker image rm --no-prune "$image"
done <<< "$images"
rm -f "$KUBECONFIG" "$STATE/kb-node-id" "$STATE/kb-creating" "$STATE/kb-kind.yaml"
log "Teardown complete"
