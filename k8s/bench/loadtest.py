#!/usr/bin/env python3
"""Concurrent load test for an OpenAI-compatible chat endpoint (stdlib only).

Streams every request so it can measure time to first token. Each prompt starts with a
unique id, so a server's prefix cache can't reuse earlier requests. For each concurrency
level it sends `--requests-per-level` requests (at least 2 per worker) and reports aggregate
output tokens/s, per-request decode tokens/s, and p50/p95 time to first token and latency.

  loadtest.py --url http://HOST:PORT/v1 --model NAME --concurrency 1,2,4,8 --json out.json
"""
import argparse
import json
import statistics
import time
import urllib.request
from concurrent.futures import ThreadPoolExecutor

FILLER = (
    "Kubernetes schedules pods onto nodes based on resource requests, taints, tolerations "
    "and affinity rules. Device plugins advertise extended resources such as GPUs, and the "
    "kubelet hands the matching device nodes to the containers that request them. "
)


def make_prompt(i: int, words: int) -> str:
    body = (FILLER * (words // len(FILLER.split()) + 1)).split()[:words]
    return (
        f"Request {i:06d}. Read the notes below, then write a numbered list of ten short "
        f"facts about them.\n\n" + " ".join(body)
    )


def one_request(args, i):
    payload = {
        "model": args.model,
        "messages": [{"role": "user", "content": make_prompt(i, args.prompt_words)}],
        "max_tokens": args.max_tokens,
        "temperature": 0,
        "stream": True,
        "stream_options": {"include_usage": True},
    }
    if args.no_thinking:
        payload["chat_template_kwargs"] = {"enable_thinking": False}
    req = urllib.request.Request(
        args.url.rstrip("/") + "/chat/completions",
        data=json.dumps(payload).encode(),
        headers={"Content-Type": "application/json"},
    )
    t0 = time.perf_counter()
    ttft = None
    chunks = 0
    usage = None
    try:
        with urllib.request.urlopen(req, timeout=args.timeout) as resp:
            for raw in resp:
                line = raw.decode("utf-8", "replace").strip()
                if not line.startswith("data:"):
                    continue
                data = line[5:].strip()
                if data == "[DONE]":
                    break
                obj = json.loads(data)
                if obj.get("usage"):
                    usage = obj["usage"]
                for ch in obj.get("choices") or []:
                    delta = ch.get("delta") or {}
                    if delta.get("content") or delta.get("reasoning_content"):
                        if ttft is None:
                            ttft = time.perf_counter() - t0
                        chunks += 1
    except Exception as e:  # report, don't print request contents
        return {"ok": False, "error": type(e).__name__}
    total = time.perf_counter() - t0
    out_tokens = (usage or {}).get("completion_tokens") or chunks
    prompt_tokens = (usage or {}).get("prompt_tokens")
    decode_time = total - (ttft or 0)
    return {
        "ok": ttft is not None,
        "ttft": ttft,
        "latency": total,
        "out_tokens": out_tokens,
        "prompt_tokens": prompt_tokens,
        "decode_tps": (out_tokens - 1) / decode_time if ttft and decode_time > 0 and out_tokens > 1 else None,
    }


def pct(values, p):
    if not values:
        return None
    values = sorted(values)
    k = max(0, min(len(values) - 1, round(p / 100 * (len(values) - 1))))
    return values[k]


def run_level(args, conc, start_id):
    n = max(args.requests_per_level, 2 * conc)
    t0 = time.perf_counter()
    with ThreadPoolExecutor(max_workers=conc) as pool:
        results = list(pool.map(lambda i: one_request(args, i), range(start_id, start_id + n)))
    wall = time.perf_counter() - t0
    ok = [r for r in results if r["ok"]]
    toks = sum(r["out_tokens"] for r in ok)
    return {
        "concurrency": conc,
        "requests": n,
        "ok": len(ok),
        "errors": sorted({r.get("error") for r in results if not r["ok"]} - {None}),
        "wall_s": round(wall, 2),
        "agg_out_tps": round(toks / wall, 1) if wall else None,
        "req_decode_tps_p50": round(pct([r["decode_tps"] for r in ok if r["decode_tps"]], 50) or 0, 1),
        "ttft_p50_s": round(pct([r["ttft"] for r in ok], 50) or 0, 3),
        "ttft_p95_s": round(pct([r["ttft"] for r in ok], 95) or 0, 3),
        "latency_p50_s": round(pct([r["latency"] for r in ok], 50) or 0, 2),
        "latency_p95_s": round(pct([r["latency"] for r in ok], 95) or 0, 2),
        "prompt_tokens": statistics.median([r["prompt_tokens"] for r in ok if r["prompt_tokens"]] or [0]),
        "out_tokens_mean": round(toks / len(ok), 1) if ok else 0,
    }, start_id + n


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--url", required=True, help="base URL ending in /v1")
    ap.add_argument("--model", required=True)
    ap.add_argument("--concurrency", default="1,2,4,8")
    ap.add_argument("--requests-per-level", type=int, default=8)
    ap.add_argument("--prompt-words", type=int, default=400)
    ap.add_argument("--max-tokens", type=int, default=256)
    ap.add_argument("--timeout", type=float, default=600)
    ap.add_argument("--no-thinking", action="store_true", help="send chat_template_kwargs enable_thinking=false")
    ap.add_argument("--label", default="")
    ap.add_argument("--json", help="append results as one JSON object per line")
    args = ap.parse_args()

    one_request(args, 999999)  # warm-up, not counted
    next_id = 0
    rows = []
    for c in [int(x) for x in args.concurrency.split(",")]:
        row, next_id = run_level(args, c, next_id)
        row["label"] = args.label
        rows.append(row)
        print(json.dumps(row), flush=True)
        if args.json:
            with open(args.json, "a") as f:
                f.write(json.dumps(row) + "\n")


if __name__ == "__main__":
    main()
