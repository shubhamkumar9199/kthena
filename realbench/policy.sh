#!/usr/bin/env bash
# shellcheck source=common.sh
source "$(dirname "$0")/common.sh"
if [[ $# != 1 ]] || ! valid_policy "$1"; then
  die "Usage: policy.sh {kvcache-aware|prefix-cache|least-request|least-latency|random}"
fi
lock_state
inspect_ownership
[[ -n $node_id ]] || die "Run setup.sh first"
block=$(k get sts kb-vllm -o 'jsonpath={.spec.template.metadata.labels.kb-block-size}')
[[ $block == 16 || $block == 32 ]] || die "Unexpected engine block size: $block"
apply_policy "$1" "$block" restart
