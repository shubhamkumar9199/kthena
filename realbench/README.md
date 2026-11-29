# Real vLLM benchmark for Kthena #2131

This harness measures whether Kthena routes a prompt to an engine with fewer cached tokens than another available engine. It runs the supplied upstream router snapshot `eb1a0438`, Qwen/Qwen3-0.6B on vLLM CPU, and the released Kthena runtime in Redis mode. Use two replicas for the original experiment. The default requests 16-token blocks. The pinned CPU backend declares a 32-token kernel constraint, so read **Unverified** before budgeting time for the first run. [Issue and simulator experiment](../.ref/issue-gap2-body.md)

## Run on the target host

Use the Ubuntu 20.04 x86_64 Docker host with the cached model. Run from this checkout, including the tracked `.ref/plugins/` directory. The scripts prepend `~/kthena-bench/bin` for kind v0.33.0, kubectl v1.35.0 and Helm v4.3.1. They use Docker 26.1.3, Bash, curl, flock, sha256sum and Python 3.8+ with its standard library. The router Dockerfile supplies Go. The HF cache must be readable at `~/kthena-bench/work/hf`, with `models--Qwen--Qwen3-0.6B` directly inside it or under `hub/`. The engine opens it read-only and offline.

1. From the repository root, create the cluster and wait for the router and both engines to advertise `bench`.

   ```bash
   cd realbench
   ./setup.sh 2
   ```

   A fresh install selects `kvcache-aware` and passes `--block-size=16` to vLLM. Rerunning setup reuses the owned cluster, reconciles the requested replica count and direct services, and preserves the selected policy. If the stock engine reports `No common block size for 16`, run `KB_BLOCK_SIZE=32 ./setup.sh 2` for the 32-token control. Use that same environment setting on subsequent setup invocations for that control. Changing size replaces the engines and their caches. Continue after setup prints `Ready`.

2. Run the two layouts. Reserve the benchmark endpoints for this probe during measurement. Run the following in the same shell so the result directory is available for the controls.

   ```bash
   kb_results=$(mktemp -d "$HOME/kthena-bench/work/kb-results-XXXXXX")
   kb_router=http://127.0.0.1:38080
   ./policy.sh kvcache-aware
   python3 gap2_probe_vllm.py "$kb_router" 40 wrong "$kb_results/kb-kvcache-aware-wrong.json"
   python3 gap2_probe_vllm.py "$kb_router" 40 tie   "$kb_results/kb-kvcache-aware-tie.json"
   ```

3. To compare the other four policies, run the same trials sequentially. Each switch updates the mounted scheduler configuration, restarts the router and waits for its rollout. Direct warmups bypass the router, including the router-side history used by `prefix-cache`.

   ```bash
   (
     set -e
     for policy in prefix-cache least-request least-latency random; do
       ./policy.sh "$policy"
       for variant in wrong tie; do
         python3 gap2_probe_vllm.py "$kb_router" 40 "$variant" "$kb_results/kb-$policy-$variant.json"
       done
     done
   )
   ```

4. Remove the owned kind cluster, its private Docker network and the locally built router tags.

   ```bash
   ./teardown.sh
   ```

The private kubeconfig and ownership records live under `~/kthena-bench/work/kb-real/`. The scripts check kind's complete node selection, Docker ownership and the recorded node ID before deletion. Teardown preserves the result files, HF cache and registry images. Kind manages its node container and anonymous node volume. The Helm release and benchmark namespace use `kb-` names. The chart supplies its fixed `kthena-router*` resource names and expects the `redis-config` ConfigMap.

### Time and resources

Allow roughly 10–40 minutes for the first image build, pulls and kind imports, depending on registry and disk speed. The target's measured vLLM startup is about 3 minutes. Engines start in parallel with a 15-minute startup probe budget and a 20-minute rollout deadline. Estimate 10–60 seconds for a policy switch, 1–10 minutes per 40-trial layout at two replicas, and about a minute for teardown. The probe reports each completed trial immediately. Timings other than the supplied startup measurement are planning estimates.

| Component | CPU request = limit | Memory request = limit | Configuration |
| --- | ---: | ---: | --- |
| Each vLLM engine | 16 | 16 GiB | FP32, 4 GiB KV cache, 4 GiB memory-backed `/dev/shm` ceiling within the memory limit, model length 4096 |
| Each runtime sidecar | 0.25 | 512 MiB | HTTP 9000, subscriber on pod loopback at 5557 with the empty topic |
| Router | 2 | 2 GiB | One replica, HTTP 8080, one active score plugin |
| Redis | 0.5 | 256 MiB | One ephemeral instance, cluster-only port 6379 |

Two replicas request **35 CPUs and 35.25 GiB** in total before system pods. Three request 51.25 CPUs and 51.75 GiB. Four require **67.5 CPUs and 68.25 GiB** plus system pods. Setup accepts one through four replicas and checks the node's allocatable CPU lower bound. Four cannot schedule on a node with 64 allocatable CPUs. A single replica supports direct serving and policy setup. The probe requires at least two and measures all deployed replicas.

The target has 64 Xeon Platinum 8375C cores, AVX-512F/VNNI, 123 GiB RAM and 578 GB free disk as of 2026-11-27. The workload uses FP32 on this CPU without AVX512-BF16, AMX or a GPU. Ordinals 0–3 bind their OpenMP workers to Linux CPU IDs 0–15, 16–31, 32–47 and 48–63 respectively. The CPU limit also applies to each engine's API process. The vLLM container receives `SYS_NICE` and an unconfined seccomp profile for NUMA operations. Disk use includes host and node copies of images, Docker build layers and transient kind import archives. [vLLM CPU deployment and affinity](https://docs.vllm.ai/en/v0.34.0/getting_started/installation/cpu/)

The one-node kind cluster uses Kubernetes 1.35.8 with kubelet `failCgroupV1: false`. The host publishes only loopback bindings. Port 38080 reaches router NodePort 30080. Ports 38081–38084 map to NodePorts 30081–30084 and select `kb-vllm-0` through `kb-vllm-3` individually. Setup installs direct Services only for requested ordinals. [Kind configuration](kind.yaml)

## What a trial measures

The driver discovers single-token pieces inside a rendered user message via vLLM's `/tokenize`. It verifies the **complete token ID arrays** of the warmups and query with the same chat options used by the router. The fixed chat header plus A or B ends on a block boundary. X and Y each span four blocks and Z spans two. A trailing content token and the chat suffix leave the last Y block available for reuse. Each trial uses fresh random content throughout every segment, including when `POST /reset_prefix_cache` succeeds. HTTP 404, 405 or 501 selects fresh-segment isolation for that pod. The manifest enables vLLM's development endpoints for reset. [Router tokenization](../pkg/kthena-router/scheduler/plugins/tokenization/tokenizer_manager.go) · [vLLM reset response](https://github.com/vllm-project/vllm/blob/v0.34.0/vllm/entrypoints/serve/dev/cache/api_router.py)

| Layout | Direct warmups on pod 0 | Direct warmup on pod 1 | Query through router | Expected reusable tokens on pods 0 / 1 at size 16¹ |
| --- | --- | --- | --- | --- |
| `wrong` | A+X, then B+Y | A + first half of Y + Z | A+Y | 64 / 96 |
| `tie` | A+X, then B+Y | A+Y | A+Y | 64 / 128 |

¹ These counts assume the checked Qwen template with a four-token header (including the fixed word) and five-token suffix. The complete query also contains a trailing content token, giving 134 prompt tokens. The driver records the actual lengths and cache usage. The B+Y warmup carries one additional unique block after Y so the probe can wait for Redis delivery beyond Y independently of the disputed owner entry.

In `wrong`, an index keyed only by each block's own tokens can credit pod 0 with all four Y blocks from B+Y. On the issue's scoring path that gives pod 0 a strict lead, even though pod 1 can reuse two more blocks. In `tie`, that index can credit both pods with the entire prefix. The tie-breaking distribution is measured. Compare the ordered Redis owners with the engine-reported cache hits in the **same row**. [Runtime block hash](../python/kthena/runtime/kv_cache_manager.py) · [Router scoring](../pkg/kthena-router/scheduler/plugins/kvcache_aware.go)

### Reading the JSON

Each output filename must be new. The driver writes one JSON document, checkpointed after each completed trial, and prints a row per trial followed by a summary. Run metadata includes image references, policy, variant, `block_size`, direct endpoints and the number of trials requested.

| Field | Meaning |
| --- | --- |
| `served_pod`, `success_delta` | The unique pod with a +1 change in `vllm:request_success_total` summed over the engine's success series. Warmup deltas must first settle at +2 on pod 0 and +1 on pod 1. |
| `routed_cached_tokens`, `cached_tokens_by_pod` | Measured `usage.prompt_tokens_details.cached_tokens`. The winner contributes its routed response. Each other engine receives its first direct replay **after** attribution, so measuring those caches cannot change the routing decision. |
| `redis_block_owners` | A pre-routing snapshot for every full query block in prompt order. Each row gives the index, `matrix:kv:block:bench@<hash>` key and Redis `HKEYS` owner IDs such as `kb-vllm-0.kb-real`. The hash uses 32-bit big-endian token IDs and the low 63 bits of the first eight SHA-256 digest bytes. |
| `reset`, `seed`, `a_end_tokens`, `y_tokens`, `prompt_tokens` | Per-pod isolation method, trial content seed and verified lengths. `a_end_tokens` includes the fixed header. |
| `missed_cached_tokens` | Maximum measured cache hit count across available pods minus the routed count. A positive value measures the cache reuse lost on this choice. |
| `served_counts`, `lower_cache_choices`, `completed` | Selection counts by pod, number of positive-loss choices and number of valid trials. |
| `valid`, `missing_warm_owners`, top-level `error` | A missing warmup event, ambiguous counter delta, absent usage or other measurement failure stops the run with a nonzero exit. A partial document retains preceding rows and the evidence collected for the failing row. |

For diagnostics on the target, use the dedicated context. Engine logs report the ordinal binding, runtime logs report Redis writes, and router logs identify tokenization or Redis query failures that can affect scoring.

```bash
kb_kubectl="$HOME/kthena-bench/bin/kubectl"
kb_config="$HOME/kthena-bench/work/kb-real/kb-kubeconfig"
"$kb_kubectl" --kubeconfig "$kb_config" --context kind-kb-real -n kb-real get pods -o wide
"$kb_kubectl" --kubeconfig "$kb_config" --context kind-kb-real -n kb-real logs kb-vllm-0 -c kb-vllm
"$kb_kubectl" --kubeconfig "$kb_config" --context kind-kb-real -n kb-real logs kb-vllm-0 -c kb-runtime
"$kb_kubectl" --kubeconfig "$kb_config" --context kind-kb-real -n kb-real logs deploy/kthena-router --tail=100
```

## Unverified

- **16-token CPU execution.** The v0.34.0 CLI accepts the requested flags. The tagged `CPUAttentionBackend` advertises `MultipleOf(32)`, and the worker raises `No common block size` if the requested size has no supported divisor. The stock Qwen CPU engine is therefore expected to reject 16 on that path. The measured host startup established FP32 and prefix caching. Running the exact image with size 16 is outstanding. The explicit 32-token control changes the engine, the `kvcache-aware` Redis block size and the probe layout together. Its JSON identifies it as a separate experiment. [v0.34.0 CLI](https://docs.vllm.ai/en/v0.34.0/cli/serve/) · [CPU kernel sizes](https://github.com/vllm-project/vllm/blob/v0.34.0/vllm/v1/attention/backends/cpu_attn.py) · [Worker selection](https://github.com/vllm-project/vllm/blob/v0.34.0/vllm/v1/worker/utils.py)
- **Target integration.** The kind bootstrap on cgroup v1, registry imports, HF cache contents and permissions, peak engine memory, NUMA topology and allowed CPU IDs, sidecar event delivery, counter timing, actual trial durations and routing results still need a target run. The startup probes, model discovery check and per-trial evidence distinguish launch and telemetry failures from a routing outcome.

Shell syntax, ShellCheck, Python compilation, YAML parsing, Helm rendering and Kubernetes schema validation were checked without a running cluster. The model manifests were checked against the repository CRDs and the prompts against Qwen's published tokenizer and chat template. The probe rechecks the operator's cached tokenizer through the live engine. [Qwen tokenizer files](https://huggingface.co/Qwen/Qwen3-0.6B/tree/main) · [Networking API types](../pkg/apis/networking/v1alpha1) · [Runtime flags](../python/kthena/runtime/app.py) · [Chart templates](../charts/kthena/charts/networking/templates/kthena-router/component) · [Scheduler schema](../pkg/kthena-router/scheduler/plugins/conf/conf.go)
