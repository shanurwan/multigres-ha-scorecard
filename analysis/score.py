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
    "backup_standby_s", "backup_primary_s", "rebuild_s", "sidecar_restart_s", "sidecar_archive_s",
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


WRITES_PER_S = 100  # run.sh's writer: 4 workers at 25 inserts/s
MIN_RATE = 0.3      # share of that, outside the longest outage, below which a run is void


def shard_times(path, t_fault, until=None):
    """(seconds not Healthy after the fault, seconds from the fault until Healthy for good),
    from the samples up to `until` if given."""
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
    after = [s for s in samples if s[0] >= t_fault and (until is None or s[0] <= until)]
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


def healthy_after_end(d, meta):
    """run.sh's own check after the writes: "yes", "no", or "" if unknown."""
    if "healthy_after_end" in meta:
        return meta["healthy_after_end"]
    # Runs from before it was recorded: run.sh logged the check only when it failed.
    timeline = os.path.join(os.path.dirname(os.path.abspath(d)), "timeline.txt")
    if not os.path.exists(timeline):
        return ""
    line = f" {os.path.basename(os.path.abspath(d))}: not Healthy 15 min after the writes ended"
    return "no" if any(line in l for l in open(timeline)) else "yes"


def write_rate(v):
    """Acknowledged inserts per second, leaving out the longest outage, or None. A long
    failover is the drill's own result; the rest of the run shows how fast the test machine was."""
    def clock(s):
        h, m, sec = s.split(":")
        return int(h) * 3600 + int(m) * 60 + float(sec)
    try:
        span = clock(v["last_event"]) - clock(v["first_event"])
    except (KeyError, ValueError, AttributeError):
        return None
    if span < 0:
        span += 86400
    span -= max((o.get("seconds", 0) for o in v.get("outages") or []), default=0)
    return v.get("acked", 0) / span if span > 0 else None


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
    if drill_name == "lite-delete-restore":
        return lite(d, meta, row, csv_path)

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
    # "Healthy for good" ends at run.sh's own check after the writes; samples after it (the
    # sampler runs 5 s longer) do not count.
    t_healthy = float(meta.get("t_healthy") or 0) or None
    healthy = healthy_after_end(d, meta)
    shard_log = os.path.join(d, "shard.log")
    row["unhealthy_s"], row["time_to_healthy_s"] = shard_times(shard_log, t_fault, t_healthy)
    if not row["time_to_healthy_s"] and healthy == "yes":
        # The last sample was bad, yet run.sh's check found the shard Healthy: Healthy from that
        # check on. Older runs did not record its time; it started when the writes ended.
        if t_healthy:
            row["time_to_healthy_s"] = f"{t_healthy - t_fault:.0f}"
        elif meta.get("t_writes_end"):
            row["unhealthy_s"], row["time_to_healthy_s"] = shard_times(shard_log, t_fault, float(meta["t_writes_end"]))
    elif healthy == "no":
        row["time_to_healthy_s"] = ""  # not Healthy for good, whatever a sample showed
    row["archive_contiguous"] = meta.get("archive_contiguous", "")
    row["archive_timelines"] = meta.get("archive_timelines", "")
    row["two_primaries_s"] = two_primaries(os.path.join(d, "primaries.log"))
    row["roles_stale_s"] = roles_stale(os.path.join(d, "primaries.log"), t_fault)
    for k in ("backup_standby_s", "backup_primary_s", "rebuild_s"):
        row[k] = meta.get(k, "")
    t_end = float(meta.get("t_end", "0") or 0)
    row["observer_errors"], row["observer_first_s"], row["observer_pre"] = observer(
        os.path.join(d, "observer.json"), t_fault, t_end)

    problems = []
    if meta.get("from_build"):
        changed = meta.get("images_before") != meta.get("images_after")
        row["note"] = f"from {meta['from_build']}; data-plane images {'changed' if changed else 'unchanged'}"
        if meta.get("pod_rolls"):
            row["note"] += f"; each pool pod replaced {meta['pod_rolls'].replace('-', ' to ')} times"
            # A changed image set should roll every pod exactly once; more is a second roll.
            if changed and meta["pod_rolls"] != "1-1":
                problems.append(f"pool pods replaced {meta['pod_rolls']} times, not once each")
        # Candidate mode records where each side should end: the target's images and sidecar.
        if meta.get("images_expected") and meta.get("images_after") != meta["images_expected"]:
            problems.append(f"pool pods run {meta.get('images_after') or 'nothing'}, not {meta['images_expected']}")
        if meta.get("sidecar_expected") and meta.get("sidecar_after") != meta["sidecar_expected"]:
            problems.append(f"pgBackRest sidecar {'present' if meta.get('sidecar_after') == 'yes' else 'absent'} after the {row['drill']}")
    if not v:
        problems.append("no verify")
    elif meta.get("candidate_mode") and not v.get("acked"):
        problems.append("no acknowledged writes: the writer never reached the cluster")
    elif v.get("lost_acked", 0):
        problems.append(f"{v['lost_acked']} acknowledged writes lost")
    if v and v.get("unexpected_rows", 0):
        problems.append(f"{v['unexpected_rows']} unexpected rows")
    if not row["time_to_healthy_s"] and healthy != "yes":
        problems.append("never Healthy again")
    if not pa:
        problems.append("no primary after")
    if meta.get("archive_ok") == "no":
        problems.append("WAL not archived on the new primary within 60 s")
    if meta.get("archive_contiguous") == "no":
        problems.append("WAL archive not contiguous (gap, missing .history or timeline jump)")
    elif meta.get("candidate_mode") and meta.get("archive_contiguous") == "unknown":
        problems.append("WAL archive could not be read")
    if meta.get("archive_failed", "0") not in ("", "0"):
        problems.append(f"{meta['archive_failed']} failed archive attempts")
    if row["drill"] == "backup-restore":
        for kind, role in (("standby", "REPLICA"), ("primary", "PRIMARY")):
            if meta.get(f"backup_{kind}_ok") != "yes":
                problems.append(f"{kind} backup failed ({meta.get(f'backup_{kind}_role', '?')})")
            elif meta.get(f"backup_{kind}_role") != role:
                problems.append(f"{kind} backup recorded as {meta.get(f'backup_{kind}_role')}")
    if row["drill"] in ("upgrade", "rollback"):
        # Restoring across the change (candidate mode): a backup before it, a standby rebuilt after.
        if "backup_pre_ok" in meta and meta.get("backup_pre_ok") != "yes":
            problems.append(f"backup before the {row['drill']} failed ({meta.get('backup_pre_role', '?')})")
        # With the sidecar, postgres archives through the WAL executable, not pgBackRest itself.
        if meta.get("sidecar_after") == "yes" and not meta.get("archive_program", "").startswith("pgbackrest-archive-wal"):
            problems.append(f"archive_command runs {meta.get('archive_program') or 'nothing'} with the sidecar")
        # Release N with the WAL executables enabled: only a test of that if release N had switched.
        if meta.get("wal_wrappers") == "yes" and row["drill"] == "upgrade" \
                and not meta.get("archive_program_before", "").startswith("pgbackrest-archive-wal"):
            problems.append(f"release N archived with {meta.get('archive_program_before') or 'nothing'}, so the WAL "
                            "executables were never in use: not a test of that case")
        if meta.get("archive_programs") and "," in meta["archive_programs"]:
            row["note"] += f"; archive_command differs across pods ({meta['archive_programs']})"
        if meta.get("sidecar_before") != meta.get("sidecar_after"):
            row["note"] += f"; pgBackRest sidecar {'added' if meta.get('sidecar_after') == 'yes' else 'removed'}"
    if "rebuild_ok" in meta:
        if meta.get("rebuild_ok") != "yes":
            problems.append("replica not rebuilt from the repository within 30 min")
        elif meta.get("pvc_replaced") != "yes":
            problems.append("rebuilt replica kept its old volume, so nothing was restored")
        elif meta.get("restore_logged") != "yes":
            problems.append("rebuilt replica's log shows no restore from the repository")
        elif meta.get("rows_primary", "") in ("", None) or meta.get("rows_primary") != meta.get("rows_rebuilt"):
            problems.append(f"rebuilt replica has {meta.get('rows_rebuilt', '?')} rows of this run, the primary {meta.get('rows_primary', '?')}")
    if row["drill"] == "backup-sidecar-kill":
        if meta.get("sidecar") == "no":
            row.update(result="skipped", note="no pgBackRest sidecar in this build")
            return append(csv_path, row)
        row["sidecar_restart_s"] = meta.get("sidecar_restart_s", "")
        row["sidecar_archive_s"] = meta.get("sidecar_archive_s", "")
        if meta.get("sidecar_killed") == "no":
            problems.append("could not kill the sidecar's process (kubectl exec failed)")
        elif not row["sidecar_restart_s"]:
            problems.append("pgBackRest sidecar not Ready again within 5 min")
        if meta.get("sidecar_archive_ok") != "yes":
            problems.append("WAL not archived within 60 s of the sidecar's restart")
        # Recorded, not judged: archive attempts fail while the restarted daemon waits for
        # multipooler to configure it (#876 saw 3 to 4).
        if meta.get("sidecar_archive_failed", "0") not in ("", "0"):
            row["note"] = f"{meta['sidecar_archive_failed']} archive attempts failed while the sidecar restarted"
    row["result"] = "fail" if problems else "pass"
    # A writer far slower than it sends means the test machine was starved: void, with the
    # verdict it would have had. Never when writes were lost or appeared: those stand.
    rate = write_rate(v) if v.get("acked") else None
    if rate is not None and rate < MIN_RATE * WRITES_PER_S:
        slow = (f"writer acknowledged {rate:.1f} inserts/s outside its longest outage, under "
                f"{MIN_RATE:.0%} of the {WRITES_PER_S}/s it sends")
        if v.get("lost_acked", 0) or v.get("unexpected_rows", 0):
            problems.append(slow)
        else:
            was = f"fail ({'; '.join(problems)})" if problems else "pass"
            row["result"], problems = "void", []
            row["note"] = "; ".join(([row["note"]] if row.get("note") else [])
                                    + [f"void: {slow}, so the test machine was too slow; was {was}"])
    if problems:
        row["note"] = "; ".join(([row["note"]] if row.get("note") else []) + problems)
    append(csv_path, row)


def lite(d, meta, row, csv_path):
    """A Lite cluster written to, backed up, deleted with its volumes and recreated from the
    same manifest: every acknowledged write must come back from the backup repository."""
    v = {}
    try:
        v = json.load(open(os.path.join(d, "verify.json")))
    except (OSError, ValueError):
        pass
    # rebuild_s: from recreating the cluster to Healthy, all of it restored from the repository.
    row.update(acked=v.get("acked", ""), lost_acked=v.get("lost_acked", ""), ambiguous=v.get("ambiguous", ""),
               rebuild_s=meta.get("restored_healthy_s", ""))
    row["backup_primary_s" if meta.get("backup_role") == "PRIMARY" else "backup_standby_s"] = meta.get("backup_s", "")
    problems = []
    if not meta.get("created_healthy_s"):
        problems.append("Lite cluster never Healthy")
    elif meta.get("gateway") == "none":
        problems.append("no multigateway Service found in the Lite cluster")
    elif meta.get("backup_ok") != "yes":
        problems.append(f"backup failed ({meta.get('backup_role', '?')})")
    elif meta.get("last_wal_archived") != "yes":
        problems.append("last WAL segment not archived before the delete")
    elif meta.get("restore_ok") != "yes":
        problems.append("recreated cluster not Healthy within 25 min")
    elif not v:
        problems.append("no verify after the restore")
    elif not v.get("acked"):
        problems.append("no acknowledged writes: the writer never reached the cluster")
    else:
        if v.get("lost_acked", 0):
            problems.append(f"{v['lost_acked']} acknowledged writes lost")
        if v.get("unexpected_rows", 0):
            problems.append(f"{v['unexpected_rows']} unexpected rows")
        if meta.get("pvcs_new") != "yes":
            problems.append("recreated cluster did not get new volumes")
    if meta.get("pvcs_left_after_delete", "0") != "0":
        problems.append(f"{meta['pvcs_left_after_delete']} volumes left after the delete")
    row["result"] = "fail" if problems else "pass"
    notes = [f"created Healthy in {meta['created_healthy_s']} s"] if meta.get("created_healthy_s") else []
    if meta.get("restore_ok") == "yes" and meta.get("restore_logged") != "yes":
        notes.append("restored pooler's log has no 'restoring from backup' line")
    row["note"] = "; ".join(notes + problems)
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
