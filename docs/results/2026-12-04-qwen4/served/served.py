import json, sys, time, urllib.request, glob, os

URL = sys.argv[1]  # e.g. http://127.0.0.1:18080
SRC = sys.argv[2]  # directory of source text for long prompts
OUT = sys.argv[3]

def call(messages, max_tokens, temp, top_p):
    body = {"model": "qwen4-35b-a3b", "messages": messages, "max_tokens": max_tokens,
            "temperature": temp, "top_p": top_p, "cache_prompt": False, "seed": 1234}
    req = urllib.request.Request(URL + "/v1/chat/completions", data=json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json"})
    t0 = time.time()
    with urllib.request.urlopen(req, timeout=1800) as r:
        d = json.load(r)
    return d.get("timings", {}), time.time() - t0

def corpus(chars):
    buf = []
    n = 0
    for p in sorted(glob.glob(os.path.join(SRC, "**", "*.cpp"), recursive=True)):
        t = open(p, errors="replace").read()
        buf.append("// FILE: " + os.path.relpath(p, SRC) + "\n" + t)
        n += len(t)
        if n >= chars:
            break
    return "".join(buf)[:chars]

SHORT = [{"role": "user", "content": "Write a Python implementation of an LRU cache with O(1) get and put, "
          "type hints, and a set of pytest tests. Explain the design briefly first."}]

cases = []
for temp, top_p, label in [(0.0, 1.0, "greedy"), (1.0, 0.95, "T1.0/top_p0.95")]:
    for i in range(3):
        cases.append(("short", label, SHORT, 512, temp, top_p))
for target_chars, name in [(110_000, "32K"), (440_000, "128K")]:
    msgs = [{"role": "user", "content": corpus(target_chars) +
             "\n\nIn a few sentences, what does this code base do?"}]
    for i in range(2):
        cases.append((name, "T1.0/top_p0.95", msgs, 256, 1.0, 0.95))

rows = []
for kind, label, msgs, mt, temp, top_p in cases:
    tm, wall = call(msgs, mt, temp, top_p)
    row = {"case": kind, "sampling": label, "prompt_n": tm.get("prompt_n"),
           "prefill_tps": round(tm.get("prompt_per_second", 0), 1),
           "predicted_n": tm.get("predicted_n"), "decode_tps": round(tm.get("predicted_per_second", 0), 2),
           "draft_n": tm.get("draft_n"), "draft_accepted": tm.get("draft_n_accepted"), "wall_s": round(wall, 1)}
    print(json.dumps(row), flush=True)
    rows.append(row)
json.dump(rows, open(OUT, "w"), indent=1)
