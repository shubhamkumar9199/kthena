# Reproducing #2131 on real vLLM

These are the scripts behind the numbers in volcano-sh/kthena#2155. They run on one x86 Docker host with no GPU. I used a 64-core host; each vLLM pod takes 16 cores.

## Minimal case without a cluster

`TestKVCacheAware_ScorePrefersReusablePrefix` from #2155 is the smallest reproduction. Copy that test onto main and run:

    go test -run TestKVCacheAware_ScorePrefersReusablePrefix ./pkg/kthena-router/scheduler/plugins/

It uses one token per block. The prompt is A+Y. Pod-0 cached A+X and B+Y; pod-1 cached A plus the first block of Y. On main, pod-0 scores 100 and pod-1 scores 75, so the router picks pod-0, which can reuse only A. With #2155, pod-0 scores 50 and pod-1 scores 75.

## Real vLLM

The setup is kind, then:

- 2 × vLLM v0.34.0 CPU (`vllm/vllm-openai-cpu:v0.34.0-x86_64`) running Qwen/Qwen3-0.6B, with prefix caching on, KV events over ZMQ, `--enable-prompt-tokens-details`, and 32-token blocks (the CPU backend needs a multiple of 32).
- The kthena runtime sidecar in Redis mode, and Redis.
- The kthena router with only kvcache-aware enabled (`.ref/plugins/router-config-kvcache-aware.yaml`) and `blockSizeToHash` set to 32.
- The router and runtime are built from the checkout that contains `realbench/`, so main and the PR use the same steps.

Layout: put a kthena checkout at `~/kthena-bench/src` with `realbench/` and `.ref/` inside it. Put kind, kubectl and helm in `~/kthena-bench/bin`, and the Hugging Face cache with Qwen3-0.6B at `~/kthena-bench/work/hf`. Then:

    cd ~/kthena-bench/src/realbench
    KB_BLOCK_SIZE=32 KB_RUNTIME_FROM_SOURCE=1 ./setup.sh 2
    ./policy.sh kvcache-aware
    python3 gap2_probe_vllm.py http://127.0.0.1:38080 40 wrong out-wrong.json
    python3 gap2_probe_vllm.py http://127.0.0.1:38080 40 tie   out-tie.json
    ./teardown.sh

With #2155 checked out, add `KB_HASH_MODE=chained` to the probe commands. The probe uses it only to compute the Redis keys it reads.

## What one trial does (gap2_probe_vllm.py)

1. Resets both engines' prefix caches with vLLM's `/reset_prefix_cache`. Each trial uses fresh random content.
2. Sends warm-ups straight to the pods, bypassing the router. The prompt is A+Y (128 + 128 tokens).
   - wrong: pod-0 gets A+X and B+Y; pod-1 gets A + the first half of Y + Z.
   - tie: pod-0 gets A+X and B+Y; pod-1 gets A+Y.
3. Reads the Redis owners of the query's block keys. These show which pods the router will credit for each block.
4. Sends A+Y once through the router. It finds the pod that served it from the change in each pod's `vllm:request_success_total` metric.
5. Records `usage.prompt_tokens_details.cached_tokens` from that response. This is vLLM's own count of prompt tokens reused from its cache.
6. Replays the same prompt straight on the other pod and reads its `cached_tokens`. The "better pod" is the one with the higher count. A trial counts as a miss when the router picked the pod with fewer cached tokens.

On main the router picked the better pod 0/40 times (wrong) and 7/40 times (tie). With #2155 it picked it 40/40 times in both layouts.
