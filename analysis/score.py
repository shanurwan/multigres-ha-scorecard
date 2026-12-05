#!/usr/bin/env python3
"""Turn one drill directory into one scorecard row.

  score.py drill <dir> <csv> <build> <started>
  score.py bootstrap-failed <run dir> <csv>
"""
import csv
import datetime
import json
import os
import sys

COLUMNS = [
    "date", "build", "started", "drill", "repeat", "result",
    "primary_before", "primary_after", "failover",
    "write_gap_s", "acked", "lost_acked", "ambiguous",
    "unhealthy_s", "time_to_healthy_s", "archive_ok", "archive_s",
    "archive_contiguous", "archive_timelines", "two_primaries_s", "roles_stale_s",
    "observer_errors", "observer_first_s", "observer_pre", "note",
]


def kv(path):
    out = {}
    if os.path.exists(path):
        for line in open(path):
            if "=" in line:
                k, v = line.rstrip("\n").split("=", 1)
                out[k] = v
    return out


def shard_times(path, t_fault):
    """(seconds not Healthy after the fault, seconds from the fault until Healthy for good)."""
    samples = []
    if os.path.exists(path):
        for line in open(path):
            p = line.split()
            if len(p) >= 3:
                try:
                    t = float(p[0])
                except ValueError:
                    continue
                ok = p[1] == "Healthy" and p[2].split("/")[0] == p[2].split("/")[-1] != "0"
                samples.append((t, ok))
    after = [s for s in samples if s[0] >= t_fault]
    if not after:
        return "", ""
    bad = 0.0
    for (t, ok), (t2, _) in zip(after, after[1:]):
        if not ok:
            bad += t2 - t
    last_bad = max((t for t, ok in after if not ok), default=None)
    if last_bad is None:
        return "0", "0"
    back = next((t for t, ok in after if t > last_bad and ok), None)
    return f"{bad:.0f}", (f"{back - t_fault:.0f}" if back else "")


def iso(s):
    return datetime.datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()


def observer(path, t_fault, t_end):
    """(distinct error/fatal findings from the fault to the end, seconds from the fault to the
    first one, distinct error/fatal findings in the cycles before the fault)."""
    try:
        h = json.load(open(path))
    except (OSError, ValueError):
        return "", "", ""
    during, before, first = set(), set(), None
    for c in h.get("cycles") or []:
        t = iso(c["cycleEnd"])
        # The observer's cycle findings carry "level"; its classified lists carry "severity".
        bad = {f.get("key") or f"{f.get('check')}|{f.get('component')}|{f.get('message')}"
               for f in c.get("findings") or [] if (f.get("severity") or f.get("level")) in ("error", "fatal")}
        if t < t_fault:
            before |= bad
        elif t <= t_end + 1:
            during |= bad
            if bad and first is None:
                first = t - t_fault
    new = during - before
    return str(len(new)), (f"{first:.0f}" if first is not None and new else ""), str(len(before))


def two_primaries(path):
    """Seconds in which more than one Postgres reported it was not in recovery."""
    if not os.path.exists(path):
        return ""
    rows = []
    for line in open(path):
        p = line.split()
        if len(p) >= 2 and "/" in p[1]:
            try:
                rows.append((float(p[0]), int(p[1].split("/")[0])))
            except ValueError:
                pass
    return f"{sum(t2 - t for (t, n), (t2, _) in zip(rows, rows[1:]) if n > 1):.0f}"


def roles_stale(path, t_fault):
    """Seconds after the fault in which exactly one Postgres was primary but the Shard's
    status.podRoles named a different pod, or none, as PRIMARY."""
    if not os.path.exists(path):
        return ""
    rows = []
    for line in open(path):
        p = line.split()
        if len(p) != 4 or not p[3].startswith("roles="):
            continue
        try:
            t = float(p[0]); n = int(p[1].split("/")[0])
        except ValueError:
            continue
        rows.append((t, n == 1 and p[2] != p[3][len("roles="):]))
    if not rows:
        return ""
    after = [r for r in rows if r[0] >= t_fault]
    return f"{sum(t2 - t for (t, s), (t2, _) in zip(after, after[1:]) if s):.0f}"


def append(csv_path, row):
    # Older files may have fewer columns: rewrite them with the current header.
    if os.path.exists(csv_path):
        with open(csv_path, newline="") as f:
            r = csv.DictReader(f)
            if r.fieldnames != COLUMNS:
                old = list(r)
                with open(csv_path, "w", newline="") as g:
                    w = csv.DictWriter(g, fieldnames=COLUMNS)
                    w.writeheader()
                    for o in old:
                        w.writerow({k: o.get(k, "") for k in COLUMNS})
    new = not os.path.exists(csv_path)
    os.makedirs(os.path.dirname(csv_path), exist_ok=True)
    with open(csv_path, "a", newline="") as f:
        w = csv.DictWriter(f, fieldnames=COLUMNS)
        if new:
            w.writeheader()
        w.writerow({k: row.get(k, "") for k in COLUMNS})


def drill(d, csv_path, build, started):
    meta = kv(os.path.join(d, "meta.txt"))
    name = os.path.basename(d.rstrip("/"))
    drill_name, _, rep = name.rpartition("-")
    row = {"date": started[:8], "build": build, "started": started, "drill": drill_name, "repeat": rep}
    if "skipped" in meta:
        row.update(result="skipped", note=meta["skipped"])
        return append(csv_path, row)

    v = {}
    try:
        v = json.load(open(os.path.join(d, "verify.json")))
    except (OSError, ValueError):
        row["note"] = "verify failed"
    gap = max((o.get("seconds", 0) for o in v.get("outages") or []), default=0)
    row.update(
        primary_before=meta.get("primary_before", ""),
        primary_after=meta.get("primary_after", ""),
        write_gap_s=f"{gap:.1f}" if v else "",
        acked=v.get("acked", ""),
        lost_acked=v.get("lost_acked", ""),
        ambiguous=v.get("ambiguous", ""),
    )
    pb, pa = row["primary_before"], row["primary_after"]
    row["failover"] = "" if not (pb and pa) else ("yes" if pb != pa else "no")
    row["archive_ok"] = meta.get("archive_ok", "")
    row["archive_s"] = meta.get("archive_s", "")
    t_fault = float(meta.get("t_fault", "0") or 0)
    row["unhealthy_s"], row["time_to_healthy_s"] = shard_times(os.path.join(d, "shard.log"), t_fault)
    row["archive_contiguous"] = meta.get("archive_contiguous", "")
    row["archive_timelines"] = meta.get("archive_timelines", "")
    row["two_primaries_s"] = two_primaries(os.path.join(d, "primaries.log"))
    row["roles_stale_s"] = roles_stale(os.path.join(d, "primaries.log"), t_fault)
    t_end = float(meta.get("t_end", "0") or 0)
    row["observer_errors"], row["observer_first_s"], row["observer_pre"] = observer(
        os.path.join(d, "observer.json"), t_fault, t_end)

    problems = []
    if meta.get("from_build"):
        changed = meta.get("images_before") != meta.get("images_after")
        row["note"] = f"from {meta['from_build']}; data-plane images {'changed' if changed else 'unchanged'}"
    if not v:
        problems.append("no verify")
    elif v.get("lost_acked", 0):
        problems.append(f"{v['lost_acked']} acknowledged writes lost")
    if v and v.get("unexpected_rows", 0):
        problems.append(f"{v['unexpected_rows']} unexpected rows")
    if not row["time_to_healthy_s"]:
        problems.append("never Healthy again")
    if not pa:
        problems.append("no primary after")
    if meta.get("archive_ok") == "no":
        problems.append("WAL not archived on the new primary within 60 s")
    if meta.get("archive_contiguous") == "no":
        problems.append("WAL archive not contiguous (gap, missing .history or timeline jump)")
    if meta.get("archive_failed", "0") not in ("", "0"):
        problems.append(f"{meta['archive_failed']} failed archive attempts")
    row["result"] = "fail" if problems else "pass"
    if problems:
        row["note"] = "; ".join(([row["note"]] if row.get("note") else []) + problems)
    append(csv_path, row)


def bootstrap_failed(run_dir, csv_path):
    b = kv(os.path.join(run_dir, "build.txt"))
    append(csv_path, {
        "date": b.get("started", "")[:8], "build": b.get("build", ""), "started": b.get("started", ""),
        "drill": "bootstrap", "repeat": "1", "result": "fail", "note": "cluster never Healthy",
    })


if __name__ == "__main__":
    if sys.argv[1] == "drill":
        drill(*sys.argv[2:6])
    elif sys.argv[1] == "bootstrap-failed":
        bootstrap_failed(*sys.argv[2:4])
    else:
        sys.exit(__doc__)
