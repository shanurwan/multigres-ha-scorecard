#!/usr/bin/env python3
"""Summarise one run directory: analyze.py <run dir> [...]. Times are seconds after the fault
(partition) or after the heal. Python 3.9, stdlib only."""
import sys, os, re, collections


def kv(path):
    d = {}
    for line in open(path):
        for tok in line.split():
            if "=" in tok:
                k, v = tok.split("=", 1)
                d[k] = v
    return d


def rows(path, prefix=None):
    if not os.path.exists(path):
        return []
    out = []
    for line in open(path, errors="replace"):
        f = line.rstrip("\n").split("|")
        if prefix and f[0] != prefix:
            continue
        out.append(f)
    return out


def near(samples, t):
    """Sample (t, ...) closest to t, within 6 s."""
    best = min(samples, key=lambda s: abs(s[0] - t), default=None)
    return best if best and abs(best[0] - t) <= 6 else None


def run(d):
    b = kv(os.path.join(d, "build.txt"))
    tf, th = float(b["t_fault"]), float(b.get("t_heal") or 1e12)
    te = float(b.get("t_end", 0) or 0)
    st = {}
    for line in open(os.path.join(d, "settings.txt")):
        if "=" in line:
            k, v = line.strip().split("=", 1)
            st[k] = v
    maxc, sres = int(st["max_connections"]), int(st["superuser_reserved_connections"])
    S = [(float(f[1]), int(f[2]), int(f[3]), int(f[4]), int(f[5]), f[6]) for f in rows(os.path.join(d, "primary-activity.psv"), "S")]
    base = [s for s in S if s[0] < tf]
    fault = [s for s in S if tf <= s[0] < th]
    rec = [s for s in S if s[0] >= th]
    o = collections.OrderedDict()
    o["run"] = os.path.basename(d)
    o["max_connections"] = maxc
    o["superuser_reserved"] = sres
    o["ssn"] = st.get("synchronous_standby_names")
    o["baseline client backends (min-max)"] = f"{min(s[1] for s in base)}-{max(s[1] for s in base)}" if base else "?"
    o["baseline active heartbeat (max)"] = max((s[2] for s in base), default="?")
    first = next((s for s in fault if s[2] >= 2), None)
    o["first sample with >=2 active heartbeat backends (s after fault)"] = round(first[0] - tf, 1) if first else "never"
    for m in (1, 3, 5, 10, 15):
        s = near(fault, tf + 60 * m)
        o[f"@{m}min: active heartbeat / client backends / SyncRep"] = f"{s[2]} / {s[1]} / {s[3]}" if s else "-"
    o["peak active heartbeat during fault"] = max((s[2] for s in fault), default="-")
    o["peak client backends during fault"] = max((s[1] for s in fault), default="-")
    e1 = next((s for s in fault if s[1] >= maxc - sres), None)
    e2 = next((s for s in fault if s[1] >= maxc), None)
    o[f"client backends >= {maxc - sres} (non-superuser slots gone), s after fault"] = round(e1[0] - tf, 1) if e1 else "never"
    o[f"client backends >= {maxc} (all slots), s after fault"] = round(e2[0] - tf, 1) if e2 else "never"
    o["fault phase length s"] = round(th - tf, 1) if th < 1e12 else "no heal recorded (run aborted)"
    # Breakdown at the end of the fault.
    B = rows(os.path.join(d, "primary-activity.psv"), "B")
    lastt = max((float(f[1]) for f in B if float(f[1]) < th), default=None)
    if lastt:
        o["backends at end of fault (state/wait/user/query: count, oldest s)"] = "; ".join(
            f"{f[2]}/{f[4] or '-'}/{f[6]}/{f[7].strip()[:40]}: {f[8]}, {f[9]}s" for f in B if float(f[1]) == lastt)
    # Probes.
    P = [(f[0], f[1], float(f[2]), float(f[3]), int(f[4]), f[5].strip() if len(f) > 5 else "") for f in rows(os.path.join(d, "probes.psv")) if len(f) >= 5 and f[1] != "exec"]
    for k in ("login", "write", "read", "direct"):
        fl = [p for p in P if p[1] == k and p[0] == "fault"]
        bad = [p for p in fl if p[4] != 0]
        o[f"probe {k}: fault ok/total"] = f"{len(fl) - len(bad)}/{len(fl)}"
        if bad:
            p = bad[0]
            o[f"probe {k}: first failure s after fault, rc, text"] = f"{round(p[2] - tf, 1)}, rc={p[4]}{' (timeout 10s)' if p[4] == 124 else ''}, '{p[5][:160]}'"
        base_bad = [p for p in P if p[1] == k and p[0] == "base" and p[4] != 0]
        if base_bad:
            o[f"probe {k}: BASELINE failures"] = f"{len(base_bad)} e.g. '{base_bad[0][5][:120]}'"
        texts = collections.Counter(re.sub(r"\d+", "N", p[5])[:100] for p in bad)
        if texts:
            o[f"probe {k}: fault error kinds"] = "; ".join(f"{c}x '{t}'" for t, c in texts.most_common(4))
    # Writer.
    W = [(float(f[1]), float(f[2]), int(f[3]), f[4].strip() if len(f) > 4 else "") for f in rows(os.path.join(d, "writer.psv")) if len(f) >= 4 and re.match(r"^\d", f[0])]
    wf = [w for w in W if tf <= w[0] < th]
    if W:
        o["writer during fault: ok/total"] = f"{sum(1 for w in wf if w[2] == 0)}/{len(wf)}"
        ek = collections.Counter(("timeout15s" if w[2] == 124 else re.sub(r"\d+", "N", w[3])[:100]) for w in wf if w[2] != 0)
        o["writer during fault: errors"] = "; ".join(f"{c}x {t}" for t, c in ek.most_common(4))
        lastok = max((w[0] for w in W if w[0] < tf and w[2] == 0), default=None)
        firstbad = next((w for w in W if w[0] >= tf - 20 and w[2] != 0), None)
        o["writer: first failed write starts at (s after fault)"] = round(firstbad[0] - tf, 1) if firstbad else "none"
        rok = next((w for w in W if w[0] >= th and w[2] == 0), None)
        o["writer: first ok write started after heal (s)"] = round(rok[0] - th, 1) if rok else "none"
    # Status.
    T = [(f[0], float(f[1]), f[2], f[3], f[4] if len(f) > 4 else "") for f in rows(os.path.join(d, "status.psv")) if len(f) >= 4]
    for ph in ("fault", "recover"):
        x = [t for t in T if t[0] == ph]
        o[f"shard phase during {ph}"] = ",".join(sorted(collections.Counter(t[2] for t in x)))
        o[f"podRoles during {ph}"] = " | ".join(sorted(set(t[3] for t in x)))
    restarts = collections.defaultdict(set)
    for t in T:
        for tok in t[4].split():
            name, _, v = tok.partition("=")
            restarts[name].add(v.split("/")[-1])
    o["pods whose restart count changed during run"] = ", ".join(f"{k}:{'->'.join(sorted(v))}" for k, v in restarts.items() if len(v) > 1) or "none"
    # Recovery.
    def first_after(pred):
        s = next((s for s in rec if pred(s)), None)
        return round(s[0] - th, 1) if s else "never"
    o["recovery: replication conns >= 2 (s after heal)"] = first_after(lambda s: s[4] >= 2)
    o["recovery: active heartbeat <= 1 (s after heal)"] = first_after(lambda s: s[2] <= 1)
    bmax = max((s[1] for s in base), default=10)
    o[f"recovery: client backends <= baseline max {bmax} (s after heal)"] = first_after(lambda s: s[1] <= bmax)
    for k in ("write", "direct"):
        p = next((p for p in P if p[0] == "recover" and p[1] == k and p[4] == 0), None)
        o[f"recovery: first ok {k} probe started (s after heal)"] = round(p[2] - th, 1) if p else "never"
    o["recovery phase length s"] = round(te - th, 1) if te else "?"
    return o


for d in sys.argv[1:]:
    for k, v in run(d.rstrip("/")).items():
        print(f"{k}: {v}")
    print()
