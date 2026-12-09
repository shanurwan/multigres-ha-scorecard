#!/usr/bin/env python3
"""Build the static scorecard page from results/scorecard.csv.

  page.py <csv> <out html>

One block per build, newest first. A number is marked when it is worse than
the previous build's value for the same drill (median over repeats).
"""
import csv
import html
import os
import statistics
import sys
from collections import OrderedDict

METRICS = [("write_gap_s", "Write gap (s)"), ("lost_acked", "Acked writes lost"),
           ("time_to_healthy_s", "Time to Healthy (s)"), ("archive_s", "WAL archived after switch (s)"),
           ("two_primaries_s", "Two primaries (s)"), ("roles_stale_s", "podRoles wrong (s)"),
           ("observer_errors", "Observer errors")]
SLACK = {"write_gap_s": 1.5, "time_to_healthy_s": 1.5, "lost_acked": 1.0, "archive_s": 2.0, "observer_errors": 1.0, "two_primaries_s": 1.0, "roles_stale_s": 1.5}  # factor before "worse"


def num(x):
    try:
        return float(x)
    except (TypeError, ValueError):
        return None


def median(rows, key):
    vals = [v for v in (num(r[key]) for r in rows) if v is not None]
    return statistics.median(vals) if vals else None


def main(csv_path, out):
    rows = list(csv.DictReader(open(csv_path))) if os.path.exists(csv_path) else []
    builds = OrderedDict()
    for r in rows:
        builds.setdefault((r["started"], r["build"]), []).append(r)
    order = sorted(builds, reverse=True)
    # A void run (the test environment failed, not Multigres) is shown but never used as the
    # previous build for comparisons.
    scored = [k for k in order if any(r["result"] != "void" for r in builds[k])]

    def worse(key, cur, prev):
        if cur is None or prev is None:
            return False
        if key == "observer_errors":
            return False  # informational: more findings is not a regression by itself
        if key in ("lost_acked", "two_primaries_s"):
            return cur > prev
        return cur > max(prev * SLACK[key], prev + 2)

    parts = []
    for i, k in enumerate(order):
        started, build = k
        older = [o for o in scored if o < k]
        prev = builds[older[0]] if older else []
        rs = builds[k]
        fails = sum(r["result"] == "fail" for r in rs)
        if all(r["result"] == "void" for r in rs):
            head = "void: the test environment failed during this run, see the notes"
        else:
            head = "all drills passed" if not fails else f"{fails} of {len(rs)} runs failed"
        parts.append(f'<section><h2><code>{html.escape(build)}</code> <small>{html.escape(started)} · {head}</small></h2>')
        parts.append("<table><tr><th>Drill</th><th>Runs</th><th>Result</th>"
                     + "".join(f"<th>{h}</th>" for _, h in METRICS) + "<th>Failover</th><th>Note</th></tr>")
        by = OrderedDict()
        for r in rs:
            by.setdefault(r["drill"], []).append(r)
        for drill, dr in by.items():
            pdr = [r for r in prev if r["drill"] == drill]
            if all(r["result"] == "void" for r in dr):
                res = "void"
            else:
                res = "fail" if any(r["result"] == "fail" for r in dr) else ("pass" if dr[0]["result"] != "skipped" else "skipped")
            cells = []
            for key, _ in METRICS:
                cur, p = median(dr, key), median(pdr, key)
                txt = "" if cur is None else (f"{cur:.0f}" if key == "lost_acked" else f"{cur:.1f}")
                cls = ' class="worse"' if worse(key, cur, p) else ""
                cells.append(f"<td{cls}>{txt}</td>")
            fo = ", ".join(sorted({r["failover"] for r in dr if r["failover"]}))
            notes = "; ".join(sorted({r["note"] for r in dr if r["note"]}))
            parts.append(f'<tr><td>{html.escape(drill)}</td><td>{len(dr)}</td><td class="{res}">{res}</td>'
                         + "".join(cells) + f"<td>{fo}</td><td>{html.escape(notes)}</td></tr>")
        parts.append("</table></section>")

    body = "\n".join(parts) or "<p>No builds scored yet.</p>"
    page = f"""<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Multigres HA scorecard</title>
<style>
body{{font:15px/1.5 system-ui,sans-serif;max-width:980px;margin:2rem auto;padding:0 1rem;color:#1d1d1f}}
table{{border-collapse:collapse;width:100%;margin:.5rem 0 2rem}}th,td{{text-align:left;padding:.35rem .6rem;border-bottom:1px solid #e3e3e6}}
th{{font-weight:600;font-size:13px;color:#555}}small{{font-weight:400;color:#666;font-size:14px}}
.pass{{color:#1a7f37}}.fail{{color:#c62828;font-weight:600}}.skipped{{color:#888}}.void{{color:#888;font-style:italic}}.worse{{background:#fff4e5;font-weight:600}}
@media(prefers-color-scheme:dark){{body{{background:#161618;color:#e8e8ea}}th{{color:#aaa}}td,th{{border-color:#333}}.worse{{background:#4a3410}}}}
</style></head><body>
<h1>Multigres HA scorecard</h1>
<p>Failure drills against each Multigres operator <code>current</code> build on a three-zone Kind cluster.
Write gap is the longest stretch with no acknowledged insert. Highlighted cells are worse than the previous build.
Raw data: <a href="scorecard.csv">scorecard.csv</a>.</p>
{body}
</body></html>
"""
    os.makedirs(os.path.dirname(out), exist_ok=True)
    open(out, "w").write(page)
    if os.path.exists(csv_path):
        open(os.path.join(os.path.dirname(out), "scorecard.csv"), "w").write(open(csv_path).read())


if __name__ == "__main__":
    main(*sys.argv[1:3])
