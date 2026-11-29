#!/usr/bin/env bash
# Usage: kb-ab.sh SRC_DIR LABEL [REPS] [POLICIES]
# Builds router and runtime from ~/kthena-bench/SRC_DIR, then runs the #2131 probe.
set -euo pipefail
src=$1 label=$2 reps=${3-1} policies=${4-kvcache-aware}
out="$HOME/kthena-bench/work/results/fix-ab"
mkdir -p "$out"
rm -f "$out/$label.done" "$out/$label.failed"
trap 'echo "failed at line $LINENO" > "$out/$label.failed"' ERR
cd "$HOME/kthena-bench/$src/realbench"
export PATH="$HOME/kthena-bench/bin:$PATH"
router=http://127.0.0.1:38080
wait_router() {
  for _ in $(seq 90); do
    curl --noproxy '*' -fsS --max-time 3 "$router/v1/models" >/dev/null 2>&1 && { sleep 5; return 0; }
    sleep 2
  done
  return 1
}
KB_BLOCK_SIZE=32 KB_RUNTIME_FROM_SOURCE=1 ./setup.sh 2 > "$out/setup-$label.log" 2>&1
for policy in $policies; do
  ./policy.sh "$policy" > "$out/policy-$label-$policy.log" 2>&1
  wait_router
  for r in $(seq "$reps"); do
    for v in wrong tie; do
      python3 gap2_probe_vllm.py "$router" 40 "$v" "$out/$label-$policy-$v-r$r.json" \
        > "$out/probe-$label-$policy-$v-r$r.log" 2>&1
    done
  done
done
echo DONE > "$out/$label.done"
