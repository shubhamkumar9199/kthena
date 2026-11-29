#!/usr/bin/env python3
"""Measure #2131 with real per-engine cache hits and a pre-routing Redis snapshot."""

import argparse
import fcntl
import hashlib
import json
import os
import random
import re
import string
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path
from urllib.error import HTTPError
from urllib.request import ProxyHandler, Request, build_opener


STATE = Path.home() / "kthena-bench/work/kb-real"
NAMESPACE = "kb-real"
MODEL = "bench"
HTTP = build_opener(ProxyHandler({}))
SUCCESS = re.compile(r'^vllm:request_success_total(?:\{([^}]*)\})?\s+(\S+)(?:\s+.*)?$')


def kubectl(*args):
    cmd = ["kubectl", "--kubeconfig", str(STATE / "kb-kubeconfig"), "--context", "kind-kb-real",
           "-n", NAMESPACE, *args]
    return subprocess.run(cmd, check=True, stdout=subprocess.PIPE, text=True, timeout=30).stdout


def post(url, payload):
    req = Request(url, data=json.dumps(payload).encode(), headers={"Content-Type": "application/json"})
    with HTTP.open(req, timeout=120) as response:
        return json.load(response)


def reset(url):
    deadline = time.monotonic() + 10
    while True:
        try:
            with HTTP.open(Request(url + "/reset_prefix_cache", data=b""), timeout=15) as response:
                body = response.read()
        except HTTPError as exc:
            if exc.code in (404, 405, 501):
                return "unique-segments (HTTP %d)" % exc.code
            raise
        if not body or json.loads(body)["success"] is True:
            return "reset"
        if time.monotonic() >= deadline:
            raise RuntimeError("vLLM could not release the prefix cache at " + url)
        time.sleep(0.25)


def messages(text):
    return [{"role": "user", "content": text}]


def tokenize(url, text):
    result = post(url + "/tokenize", {"model": MODEL, "messages": messages(text),
                                      "add_generation_prompt": True, "add_special_tokens": False})
    return result["tokens"]


def complete(url, text, token_count):
    result = post(url + "/v1/chat/completions", {"model": MODEL, "messages": messages(text),
                                                 "temperature": 0, "max_tokens": 1, "stream": False})
    usage = result["usage"]
    if usage["prompt_tokens"] != token_count:
        raise ValueError("%s: /tokenize predicted %d prompt tokens, usage was %r" % (url, token_count, usage))
    cached = (usage.get("prompt_tokens_details") or {}).get("cached_tokens")
    if type(cached) is not int or not 0 <= cached <= token_count:
        raise ValueError("%s: missing or invalid usage.prompt_tokens_details.cached_tokens: %r" % (url, usage))
    return cached


def alphabet(url):
    # Keep the chat template and the initial word fixed. Measure which subsequent
    # space-prefixed pieces occupy exactly one token in that context.
    samples = {word: tokenize(url, "probe " + word) for word in string.ascii_lowercase}
    first, second = samples["a"], samples["b"]
    pos = next((i for i, (a, b) in enumerate(zip(first, second)) if a != b), None)
    if pos is None or first[pos + 1:] != second[pos + 1:]:
        raise ValueError("Cannot isolate one content token in Qwen's rendered chat template")
    head, tail = first[:pos], first[pos + 1:]
    pieces = {word: ids[pos] for word, ids in samples.items()
              if len(ids) == len(first) and ids[:pos] == head and ids[pos + 1:] == tail}
    if len(set(pieces.values())) < 4 or len(set(pieces.values())) != len(pieces):
        raise ValueError("Insufficient distinct single-token pieces for this tokenizer")
    return head, tail, pieces


def layout(url, vocab, size, variant, seed):
    head, tail, pieces = vocab
    rng = random.Random(seed)
    a_end = (len(head) // size + 4) * size
    half = 2 * size

    def segment(n, different_from=None):
        first = rng.choice([word for word in pieces if word != different_from])
        return [first] + rng.choices(list(pieces), k=n - 1)

    a = segment(a_end - len(head))
    b = segment(len(a), a[0])
    x = segment(2 * half)
    y = segment(len(x), x[0])
    z = segment(half, y[half])
    query = a + y
    # An extra unique block after B+Y lets Redis attest to delivery past Y
    # without using disputed Y ownership as a condition for running the trial.
    sequences = {
        "ax": a + x,
        "by": b + y + segment(size),
        "warm1": query if variant == "tie" else a + y[:half] + z,
        "query": query,
    }
    prompts, tokens = {}, {}
    for name, seq in sequences.items():
        # Leave at least one token after the final Y block: vLLM can need the
        # last prompt token for logits even on an otherwise fully cached prompt.
        words = seq + [next(iter(pieces))]
        text = "probe " + " ".join(words)
        ids = tokenize(url, text)
        if ids != head + [pieces[word] for word in words] + tail:
            raise ValueError("BPE or chat template changed the %s token boundaries" % name)
        prompts[name], tokens[name] = text, ids
    return prompts, tokens, a_end


def successes(pods):
    counts = {}
    for pod, url in pods.items():
        with HTTP.open(url + "/metrics", timeout=8) as response:
            lines = response.read().decode().splitlines()
        values = []
        for line in lines:
            match = SUCCESS.fullmatch(line)
            if match:
                labels = (match[1] or "").split(",")
                if any(label.startswith("model_name=") for label in labels) and 'model_name="bench"' not in labels:
                    continue
                value = float(match[2])
                if not value.is_integer() or value < 0:
                    raise ValueError("Invalid success counter on %s: %s" % (pod, line))
                values.append(int(value))
        if not values:
            raise ValueError("Missing vllm:request_success_total samples for bench on " + pod)
        counts[pod] = sum(values)
    return counts


def count_delta(pods, before, total):
    deadline = time.monotonic() + 25
    while True:
        after = successes(pods)
        delta = {pod: after[pod] - count for pod, count in before.items()}
        if min(delta.values()) < 0 or sum(delta.values()) > total:
            raise ValueError("Unexpected success deltas (restart or concurrent traffic): %r" % delta)
        if sum(delta.values()) == total:
            return delta
        if time.monotonic() >= deadline:
            raise ValueError("Expected %d successes, measured %r" % (total, delta))
        time.sleep(0.25)


# KB_HASH_MODE=chained matches the #2131 fix: each block after the first
# hashes the previous block's standardized hash before its own tokens.
CHAINED = os.environ.get("KB_HASH_MODE") == "chained"


def block_keys(ids, size):
    keys = []
    parent = None
    for i in range(0, len(ids) - size + 1, size):
        data = b"".join(token.to_bytes(4, "big") for token in ids[i:i + size])
        if CHAINED and parent is not None:
            data = parent.to_bytes(8, "big") + data
        number = int.from_bytes(hashlib.sha256(data).digest()[:8], "big") & 0x7fffffffffffffff
        parent = number
        keys.append("matrix:kv:block:bench@%d" % number)
    return keys


def redis_snapshot(tokens, size, a_end, names):
    keys = {name: block_keys(ids, size) for name, ids in tokens.items()}
    # Witnesses at the ends of X, B+Y's marker and warm1 verify all three warmups.
    # Read Y's owners for the query without requiring the disputed pod-0 match.
    a_last = a_end // size - 1
    last = a_last + 4
    witnesses = [(keys["ax"][last], names[0]), (keys["by"][last + 1], names[0]),
                 (keys["warm1"][last], names[1])]
    lookup = list(dict.fromkeys(keys["query"] + [key for key, _ in witnesses]))
    lua = "local r={} for i,k in ipairs(KEYS) do r[i]=redis.call('HKEYS',k) end return r"
    deadline = time.monotonic() + 30
    while True:
        raw = kubectl("exec", "deploy/kb-redis", "--", "redis-cli", "--json", "EVAL_RO",
                      lua, str(len(lookup)), *lookup)
        fields = json.loads(raw)
        if (not isinstance(fields, list) or len(fields) != len(lookup)
                or not all(isinstance(owners, list) for owners in fields)):
            raise ValueError("Invalid Redis HKEYS reply: " + raw)
        owners = dict(zip(lookup, fields))
        missing = [(key, pod) for key, pod in witnesses if pod + "." + NAMESPACE not in owners[key]]
        if not missing or time.monotonic() >= deadline:
            return [{"block": i, "key": key, "owners": sorted(owners[key])}
                    for i, key in enumerate(keys["query"])], missing
        time.sleep(0.25)


def run_trial(row, pods, router, vocab, size, variant):
    names = list(pods)
    if os.environ.get("KB_SWAP") == "1":
        names.reverse()  # mirrored layout: the second pod takes the first pod's warmups
    row["reset"] = {pod: reset(url) for pod, url in pods.items()}
    prompts, tokens, a_end = layout(pods[names[0]], vocab, size, variant, row["seed"])
    row.update(a_end_tokens=a_end, y_tokens=4 * size, prompt_tokens=len(tokens["query"]))
    before = successes(pods)
    for name, pod in [("ax", names[0]), ("by", names[0]), ("warm1", names[1])]:
        complete(pods[pod], prompts[name], len(tokens[name]))
    warm = count_delta(pods, before, 3)
    if warm[names[0]] != 2 or warm[names[1]] != 1:
        raise ValueError("Direct warmups reached unexpected pods: %r" % warm)
    row["redis_block_owners"], missing = redis_snapshot(tokens, size, a_end, names)
    row["missing_warm_owners"] = missing
    baseline = successes(pods)
    if any(baseline[pod] != before[pod] + warm[pod] for pod in pods):
        raise ValueError("Unrelated traffic or a counter reset occurred before routing")
    routed = complete(router, prompts["query"], row["prompt_tokens"])
    delta = count_delta(pods, baseline, 1)
    served = next(pod for pod in pods if delta[pod] == 1)
    row.update(served_pod=served, success_delta=delta, routed_cached_tokens=routed)
    # The winner's routed response already measured its cache. A repeat on
    # that pod would measure the newly warmed query. Replay only on the losers.
    cached = row["cached_tokens_by_pod"] = {served: routed}
    for pod, url in pods.items():
        if pod != served:
            cached[pod] = complete(url, prompts["query"], row["prompt_tokens"])
    final = count_delta(pods, baseline, len(pods))
    if any(count != 1 for count in final.values()):
        raise ValueError("Unexpected direct replay deltas: %r" % final)
    if missing:
        raise ValueError("Warmup KV events missing in Redis. Check kb-runtime logs and the engine block size.")
    row["missed_cached_tokens"] = max(cached.values()) - routed


def save(path, result):
    with tempfile.NamedTemporaryFile("w", dir=path.parent, prefix="kb-result-", delete=False) as f:
        json.dump(result, f, indent=2)
        f.write("\n")
    os.replace(f.name, path)


def measure(args):
    sts = json.loads(kubectl("get", "sts", "kb-vllm", "-o", "json"))
    replicas = sts["spec"]["replicas"]
    status = sts["status"]
    if (not 2 <= replicas <= 4 or status.get("readyReplicas") != replicas
            or status.get("updatedReplicas") != replicas
            or status.get("observedGeneration") != sts["metadata"]["generation"]):
        raise ValueError("The probe needs 2 to 4 updated, Ready kb-vllm replicas. Run setup.sh first.")
    size = int(sts["spec"]["template"]["metadata"]["labels"]["kb-block-size"])
    if size not in (16, 32):
        raise ValueError("Unexpected kb-block-size %d" % size)
    pods = {"kb-vllm-%d" % i: "http://127.0.0.1:%d" % (38081 + i) for i in range(replicas)}
    cm = json.loads(kubectl("get", "cm", "kthena-router-config", "-o", "json"))
    annotations = cm["metadata"].get("annotations", {})
    policy = annotations.get("kb-policy")
    router = json.loads(kubectl("get", "deploy", "kthena-router", "-o", "json"))
    template = router["spec"]["template"]
    checksum = hashlib.sha256(cm["data"]["routerConfiguration"].encode()).hexdigest()
    if (not policy or annotations.get("kb-block-size") != str(size)
            or template["metadata"].get("annotations", {}).get("kb-config-sha256") != checksum
            or router["status"].get("observedGeneration") != router["metadata"]["generation"]
            or router["status"].get("updatedReplicas") != 1 or router["status"].get("availableReplicas") != 1):
        raise ValueError("Router configuration or rollout is incomplete. Run policy.sh first.")
    images = {c["name"]: c["image"] for pod_template in (sts["spec"]["template"], template)
              for c in pod_template["spec"]["containers"]}
    result = {"policy": policy, "variant": args.variant, "block_size": size, "router": args.router,
              "images": images, "pods": pods, "trials_requested": args.trials, "served_counts": dict.fromkeys(pods, 0),
              "lower_cache_choices": 0, "completed": 0, "rows": []}
    # Reserve the filename before sending traffic. Keep completed rows on failure.
    args.output.touch(exist_ok=False)
    try:
        save(args.output, result)
        vocab = alphabet(pods["kb-vllm-0"])
        result.update(template_head_tokens=len(vocab[0]), template_tail_tokens=len(vocab[1]))
        for trial in range(1, args.trials + 1):
            row = {"trial": trial, "seed": uuid.uuid4().hex, "valid": False}
            result["rows"].append(row)
            run_trial(row, pods, args.router.rstrip("/"), vocab, size, args.variant)
            row["valid"] = True
            result["served_counts"][row["served_pod"]] += 1
            result["lower_cache_choices"] += int(row["missed_cached_tokens"] > 0)
            result["completed"] += 1
            save(args.output, result)
            print(json.dumps(row), flush=True)
    except (Exception, KeyboardInterrupt) as exc:
        result["error"] = "%s: %s" % (type(exc).__name__, exc)
        save(args.output, result)
        raise
    print(json.dumps({k: v for k, v in result.items() if k != "rows"}), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("router", metavar="ROUTER_URL")
    parser.add_argument("trials", type=int, metavar="TRIALS")
    parser.add_argument("variant", choices=["tie", "wrong"])
    parser.add_argument("output", type=Path, metavar="OUT.json")
    args = parser.parse_args()
    if args.trials < 1:
        parser.error("TRIALS must be positive")
    os.environ["PATH"] = str(Path.home() / "kthena-bench/bin") + os.pathsep + os.environ["PATH"]
    try:
        with (STATE / "kb-lock").open("r+") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            measure(args)
    except BlockingIOError:
        sys.exit("Another kb-real benchmark operation is running")
    except (OSError, ValueError, KeyError, RuntimeError, subprocess.SubprocessError) as exc:
        sys.exit(str(exc))


if __name__ == "__main__":
    main()
