"""Prints a markdown before/after table from bench/results/*.json."""
import json, sys

a, b = sys.argv[1], sys.argv[2]
A = json.load(open(f"bench/results/{a}.json"))
B = json.load(open(f"bench/results/{b}.json"))

lower_is_better = lambda k: not (k.startswith("ingest_rps") or k == "ingest_requests" or k == "ingest_stored_events")
print(f"| metric | {a} | {b} | change |")
print("|---|---:|---:|---:|")
for k in A:
    if k == "site_id": continue
    va, vb = A.get(k), B.get(k)
    try:
        fa, fb = float(va), float(vb)
        if fa == 0:
            ch = ""
        elif lower_is_better(k):
            ch = f"{fa / fb:.1f}x less" if fb and fb < fa else f"{(fb - fa) / fa * 100:+.0f}%"
        else:
            ch = f"{fb / fa:.1f}x" if fb > fa else f"{(fb - fa) / fa * 100:+.0f}%"
    except (TypeError, ValueError):
        ch = ""
    print(f"| {k} | {va} | {vb} | {ch} |")
