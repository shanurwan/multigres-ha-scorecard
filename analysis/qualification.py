#!/usr/bin/env python3
"""Write one qualification run (scorecard/qualify.sh) as a markdown report.

    qualification.py <run dir> <scorecard.csv>

Every line comes from a row of the CSV or a drill's meta.txt; nothing is
inferred. Checks that were not run say so.
"""
import csv
import os
import sys


def kv(path):
    out = {}
    try:
        for line in open(path):
            if "=" in line:
                k, v = line.rstrip("\n").split("=", 1)
                out[k] = v
    except OSError:
        pass
    return out


def num(x):
    try:
        return float(x)
    except (TypeError, ValueError):
        return None


def s(x):
    """Seconds as written in the CSV, or a dash."""
    return f"{x} s" if x not in ("", None) else "-"


def mark(row):
    return "pass" if row.get("result") == "pass" else f"**{row.get('result', 'not run').upper()}**"


FAULTS = {
    "primary-pod-delete": "primary's pod deleted",
    "primary-postgres-crash": "primary's postmaster killed (SIGKILL)",
    "primary-sidecar-kill": "primary's postgres container stopped",
    "primary-node-kill": "primary's node killed for {node_down} s",
}


def under_writes(meta):
    """Whether a step's own actions finished before its writer stopped."""
    a, b = num(meta.get("t_steps_end")), num(meta.get("t_writes_end"))
    if a is None or b is None:
        return ""
    return " (all under writes)" if a <= b else f" (the last {a - b:.0f} s after the writes ended)"


def sample_interval(run_dir):
    """Mean seconds between the per-pod primary samples, across all drills."""
    gaps = []
    for d in os.listdir(run_dir):
        try:
            t = [float(l.split()[0]) for l in open(os.path.join(run_dir, d, "primaries.log")) if l.strip()]
        except (OSError, ValueError, IndexError):
            continue
        gaps += [b - a for a, b in zip(t, t[1:])]
    return sum(gaps) / len(gaps) if gaps else None


def drill_line(r, meta, b):
    d = r["drill"]
    writes = f"{r.get('lost_acked') or '?'} of {r.get('acked') or '?'} acknowledged writes lost"
    if d in FAULTS:
        fo = f"failover {r['primary_before']} to {r['primary_after']}" if r.get("failover") == "yes" else "no failover"
        tth = r.get("time_to_healthy_s")
        healthy = ("the Shard never reported itself not Healthy" if tth == "0"
                   else f"Healthy again after {s(tth)}")
        return (f"{FAULTS[d].format(node_down=b.get('node_down', '?'))}: {fo}, write gap {s(r.get('write_gap_s'))}, "
                f"{healthy}, {writes}: {mark(r)}")
    if d == "backup-restore":
        return (f"full backup on a standby ({s(r.get('backup_standby_s'))}, recorded as "
                f"{meta.get('backup_standby_role', '?')}) and on the primary ({s(r.get('backup_primary_s'))}, "
                f"{meta.get('backup_primary_role', '?')}); a standby deleted with its volume and rebuilt "
                f"{rebuilt(meta)} in {s(r.get('rebuild_s'))}, holding {meta.get('rows_rebuilt', '?')} of the "
                f"primary's {meta.get('rows_primary', '?')} rows of the run{under_writes(meta)}; {writes}: {mark(r)}")
    if d == "backup-sidecar-kill":
        if r.get("result") == "skipped":
            return "pgBackRest sidecar killed: not run, the build has no sidecar"
        failed = meta.get("sidecar_archive_failed", "")
        proc = meta.get("sidecar_process_restart_s")
        return (f"pgBackRest sidecar's process killed on the primary (`kill 1`): "
                + (f"container restarted in {proc} s (kubelet timestamps"
                   + (", delayed by the kubelet's restart back-off after the previous kill" if meta.get("sidecar_backoff") == "yes" else "")
                   + "), " if proc else "")
                + f"Ready again after {s(r.get('sidecar_restart_s'))}; then a WAL "
                f"switch, the segment archived {s(r.get('sidecar_archive_s'))} later, {failed or '0'} failed archive "
                f"attempts (the switch waits for Ready, so attempts inside the restart window are not exercised); "
                f"{writes}: {mark(r)}")
    if d == "lite-delete-restore":
        return (f"Lite cluster: Healthy after {s(meta.get('created_healthy_s'))}, a full backup "
                f"({meta.get('backup_ok', 'not run')}) partway through the writes, the last WAL segment archived "
                f"({meta.get('last_wal_archived', '?')}), the cluster deleted with its volumes and recreated from "
                f"the same manifest on new volumes ({meta.get('pvcs_new', '?')}), Healthy after "
                f"{s(meta.get('restored_healthy_s'))}, restore logged ({meta.get('restore_logged', '?')}); "
                f"{r.get('lost_acked') or '?'} of {r.get('acked') or '?'} acknowledged writes lost: {mark(r)}")
    return f"{d}: {mark(r)}"


def rebuilt(meta):
    """How the rebuilt standby is known to have come from the repository."""
    ev = []
    if meta.get("pvc_replaced") == "yes":
        ev.append("new volume")
    if meta.get("restore_logged") == "yes":
        ev.append("'restoring from backup' in its log")
    return "from the repository (" + ", ".join(ev) + ")" if ev else "(no evidence of a restore)"


def change_line(r, meta, frm, to):
    lo, _, hi = meta.get("pod_rolls", "?").partition("-")
    times = {"1": "once", "2": "twice"}
    parts = [f"each pool pod replaced {times.get(lo, lo + ' times')}" if lo == hi
             else f"pool pods replaced {lo} to {hi} times each"]
    if meta.get("sidecar_before") != meta.get("sidecar_after"):
        parts.append("pgBackRest sidecar " + ("added" if meta.get("sidecar_after") == "yes" else "removed"))
    if meta.get("archive_program_before"):
        parts.append(f"`archive_command` ran `{meta['archive_program_before']}` before")
    parts.append(f"`archive_command` runs `{meta.get('archive_program') or '?'}` afterwards"
                 + (f" (all pods: {meta['archive_programs']})" if meta.get("archive_programs") else ""))
    parts.append(f"a backup taken on {frm} beforehand ({meta.get('backup_pre_ok', 'not run')})")
    parts.append(f"after the writes, a standby rebuilt on {to} {rebuilt(meta)} in {s(meta.get('rebuild_s'))}, "
                 f"holding {meta.get('rows_rebuilt', '?')} of the primary's {meta.get('rows_primary', '?')} rows")
    parts.append(f"WAL archived {s(r.get('archive_s'))} after a switch")
    parts.append(f"write gap {s(r.get('write_gap_s'))}, {r.get('lost_acked') or '?'} of {r.get('acked') or '?'} acknowledged writes lost")
    return "; ".join(parts) + f": {mark(r)}"


def main(run_dir, csv_path):
    b = kv(os.path.join(run_dir, "build.txt"))
    started = b.get("started", "")
    rows = [r for r in csv.DictReader(open(csv_path)) if r.get("started") == started]
    by = {}
    for r in rows:
        by.setdefault(r["drill"], []).append(r)

    def meta(r):
        return kv(os.path.join(run_dir, f"{r['drill']}-{r['repeat']}", "meta.txt"))

    up = (by.get("upgrade") or [None])[0]
    down = (by.get("rollback") or [None])[0]
    release_n = meta(up).get("from_build", "?") if up else "?"
    core = f"`{b.get('core_sha', '?')[:8]}`" + (f" (#{b['core_ref']})" if b.get("core_ref", "").isdigit() else "")
    op = f"`{b.get('commit', '?')[:8]}`" + (f" (#{b['operator_ref']})" if b.get("operator_ref", "").isdigit() else "")

    out = [
        "## Kind qualification",
        "",
        f"multigres {core} with operator {op}, against release N = operator `current` build `{release_n}` "
        "(the newest scored release)"
        + (", with the WAL executables enabled (`MT_WAL_COMMAND_WRAPPERS=true` on every multipooler, set by an "
           "admission policy, on release N's pods and the candidate's alike, as a deployment-wide setting would be: "
           "neither operator has a setting for it). " if b.get("prev_wal_wrappers") == "yes" else ". ")
        + 
        f"Kind {b.get('kind', '?')}, three workers as three cells, one pooler each, `MULTI_CELL_AT_LEAST_2`, "
        f"filesystem backups on a volume shared by the workers, {b.get('arch') or '?'}, Postgres "
        f"{b.get('pg_version') or '?'} from `Dockerfile.pgctld`. Each fault was injected under acknowledged writes "
        "(4 workers, 25 inserts/s each, through the gateway); the steps that run after the writes end say so.",
        "",
    ]
    if up:
        out.append(f"- **Upgrade, {release_n} to the candidate:** {change_line(up, meta(up), release_n, 'the candidate')}.")
    else:
        out.append("- **Upgrade:** not run.")
    cand = [r for r in rows if r["drill"] not in ("upgrade", "rollback")]
    if cand:
        out.append("- **On the candidate:**")
        for r in cand:
            out.append(f"  - {drill_line(r, meta(r), b)}.")
    if down:
        out.append(f"- **Rollback to {release_n}:** {change_line(down, meta(down), 'the candidate', release_n)}.")
    else:
        out.append("- **Rollback:** not run.")

    ran = [r for r in rows if r.get("result") != "skipped"]
    lost = sum(int(num(r.get("lost_acked")) or 0) for r in ran)
    acked = sum(int(num(r.get("acked")) or 0) for r in ran)
    contiguous = [r for r in ran if r.get("archive_contiguous")]
    two = [num(r.get("two_primaries_s")) or 0 for r in ran]
    every = sample_interval(run_dir)
    out.append(
        f"- **Across the run:** {lost} of {acked} acknowledged writes lost; WAL archive contiguous, with every "
        f"timeline's history file, after {sum(r['archive_contiguous'] == 'yes' for r in contiguous)} of "
        f"{len(contiguous)} steps; more than one Postgres out of recovery for {max(two, default=0):.0f} s at most "
        + (f"(each pod sampled every {every:.1f} s on average)." if every else "(no samples)."))

    failed = [r for r in rows if r.get("result") == "fail"]
    if failed:
        out += ["", "**Failed checks:**"]
        out += [f"- {r['drill']}: {r.get('note', '')}" for r in failed]

    lite_note = "" if "lite-delete-restore" in by else "a Lite cluster, "
    if not b.get("drills", "").strip():
        lite_note = "the failover, backup and sidecar drills on the candidate (an upgrade-only run), " + lite_note
    out += [
        "",
        f"Not covered here: S3 and IRSA, arm64, {lite_note}Postgres images other than `Dockerfile.pgctld`'s, the catalog fence, "
        "slot-based replication"
        + ("" if b.get("prev_wal_wrappers") == "yes" else ", and release N with the WAL executables enabled")
        + ". Kind has no real network or "
        "disk, so timings are not comparable with EKS.",
        "",
        f"Raw evidence for every line: `{os.path.basename(run_dir)}/` (per drill: timeline, meta.txt, "
        "shard and primary samples, writer verify output).",
    ]
    print("\n".join(out))


if __name__ == "__main__":
    main(*sys.argv[1:3])
