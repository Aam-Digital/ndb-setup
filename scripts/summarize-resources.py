#!/usr/bin/env python3
"""Summarize the output of measure-resources.sh (one .tsv file per server) per service and per
compose profile. Usage: python3 -I summarize-resources.py *.tsv

Prints medians / p95 / max of each service's peak memory and mean CPU, per-instance totals by
profile with their data sizes, and the shared (non-instance) containers per server. Instance
names are never printed (server names are, in the shared-containers section)."""
import sys, statistics as st
from collections import defaultdict

if len(sys.argv) > 1 and sys.argv[1] in ("-h", "--help"):
    print(__doc__); sys.exit(0)
if len(sys.argv) < 2:
    sys.exit(__doc__)

ROLES = ["app", "couchdb", "replication-backend", "aam-backend-service", "sqs"]

def num(x):
    try: return float(x.replace(",", "."))
    except ValueError: return None

def fmt(v, spec):
    return format(v, spec) if v is not None else format("-", spec.rstrip(".0123456789f") or ">")

def pct(vals, p):
    v = sorted(vals)
    return v[min(len(v) - 1, int(round(p / 100 * (len(v) - 1))))] if v else None

hosts, conts, data, peak_from_cur = [], [], {}, 0
for f in sys.argv[1:]:
    for line in open(f):
        c = line.rstrip("\n").split("\t")
        if c[0] == "HOST": hosts.append(c[1:])
        elif c[0] == "C" and c[1] != "host":
            conts.append(dict(host=c[1], project=c[2], profile=c[3], service=c[4], up_h=num(c[5]),
                              cpu=num(c[6]), cur=num(c[7]), peak=num(c[8]), jvm=c[10]))
            # no memory.peak (kernels before 5.19): current use is the best lower bound for the peak
            if conts[-1]["peak"] is None and conts[-1]["cur"] is not None:
                conts[-1]["peak"] = conts[-1]["cur"]; peak_from_cur += 1
        elif c[0] == "D" and c[1] != "host":
            data[(c[1], c[2])] = [num(x) for x in c[3:6]]

# a standalone container ("(none)") named like a role is still a shared one
is_inst = lambda x: x["service"] in ROLES and x["project"] != "(none)"
inst = [x for x in conts if is_inst(x)]
print(f"hosts: {len(hosts)}   instance containers: {len(inst)}   other containers: {len(conts)-len(inst)}")
if peak_from_cur:
    print(f"WARNING: {peak_from_cur} containers report no peak memory; their current memory is counted as peak (a lower bound)")
print()

print("## Per service (memory = peak since container start, CPU = mean cores since start)")
print(f"{'service':22}{'n':>4}{'mem p50':>9}{'p95':>7}{'max':>7}{'cpu p50':>9}{'p95':>7}{'max':>7}{'min uptime h':>14}")
for r in ROLES:
    xs = [x for x in inst if x["service"] == r]
    if not xs: continue
    m = [x["peak"] for x in xs if x["peak"] is not None]
    c = [x["cpu"] for x in xs if x["cpu"] is not None]
    mx = lambda v: max(v) if v else None
    print(f"{r:22}{len(xs):>4}{fmt(pct(m,50),'>9.0f')}{fmt(pct(m,95),'>7.0f')}{fmt(mx(m),'>7.0f')}"
          f"{fmt(pct(c,50),'>9.3f')}{fmt(pct(c,95),'>7.3f')}{fmt(mx(c),'>7.3f')}"
          f"{fmt(min((x['up_h'] for x in xs if x['up_h'] is not None), default=None),'>14.1f')}")

print("\n## Per instance, grouped by profile (sum of its containers)")
by_inst = defaultdict(list)
for x in inst: by_inst[(x["host"], x["project"])].append(x)
by_prof = defaultdict(list)
for k, xs in by_inst.items():
    d = data.get(k, [None] * 3)
    by_prof[xs[0]["profile"]].append((sum(x["peak"] or 0 for x in xs), sum(x["cur"] or 0 for x in xs),
                                      sum(x["cpu"] or 0 for x in xs), d[0], d[1]))
for p, rows in sorted(by_prof.items()):
    pk, cu, cp, db, sq = zip(*rows)
    dbv = [v for v in db if v is not None]; sqv = [v for v in sq if v is not None]
    print(f"{p:28} n={len(rows):<3} mem peak p50/p95/max {pct(pk,50):.0f}/{pct(pk,95):.0f}/{max(pk):.0f} MB"
          f"   mem now p50 {pct(cu,50):.0f} MB   cpu p50/max {pct(cp,50):.3f}/{max(cp):.3f}"
          + (f"   couchdb disk p50/max {pct(dbv,50):.0f}/{max(dbv):.0f} MB" if dbv else "")
          + (f"   sqs disk p50/max {pct(sqv,50):.0f}/{max(sqv):.0f} MB" if sqv else ""))

print("\n## Data-size dependence (couchdb peak memory vs. data size)")
pairs = [(data[(x['host'], x['project'])][0], x["peak"]) for x in inst
         if x["service"] == "couchdb" and x["peak"] is not None
         and (x["host"], x["project"]) in data and data[(x['host'], x['project'])][0]]
if len(pairs) > 2:
    xs, ys = zip(*pairs)
    try:
        s, i = st.linear_regression(xs, ys)
        print(f"couchdb peak MB ~= {i:.0f} + {s:.3f} * data MB  (n={len(pairs)}, r={st.correlation(xs, ys):.2f})")
    except st.StatisticsError: pass

jvm = {x["jvm"] for x in inst if x["service"] == "aam-backend-service"}
if jvm: print("\naam-backend-service JVM memory flags seen:", "; ".join(sorted(jvm)))

print("\n## Hosts")
for h in hosts: print("  " + "  ".join(h[1:]))
print("\n## Shared / non-instance containers (per host)")
for x in conts:
    if not is_inst(x):
        print(f"  {x['host']:<20}{x['service']:<28}peak {x['peak'] or 0:>6.0f} MB  cpu {x['cpu'] or 0:.3f}")
