#!/usr/bin/env bash
# Score one Multigres operator `current` build.
#
# Deploys the build on a fresh Kind cluster, runs each drill REPEAT times with
# a writer recording every acknowledged insert, appends one row per run to
# results/scorecard.csv, rebuilds the page, and deletes the cluster.
#
#   scorecard/run.sh                                  newest build; skip if already scored
#   FORCE=1 scorecard/run.sh                          score it again
#   DRILLS=primary-pod-delete REPEAT=1 scorecard/run.sh
#   KEEP=1 scorecard/run.sh                           leave the cluster up afterwards
#
# scorecard/qualify.sh runs this in candidate mode (CANDIDATE set) for builds that are not
# released yet; see "which build" below. Candidate mode adds backup, restore, sidecar and Lite
# drills and stricter upgrade checks; without it, the nightly scorecard runs as before.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
. "$here/lib.sh"

qualify="${CANDIDATE:+yes}"
if [ -n "$qualify" ]; then
  DRILLS="${DRILLS:-primary-pod-delete primary-postgres-crash primary-sidecar-kill primary-node-kill backup-restore backup-sidecar-kill lite-delete-restore}"
else
  DRILLS="${DRILLS:-primary-pod-delete primary-postgres-crash primary-sidecar-kill primary-node-kill}"
fi
REPEAT="${REPEAT:-2}"
WRITE_FOR="${WRITE_FOR:-150}"   # seconds of writes per drill
FAULT_AT="${FAULT_AT:-20}"      # seconds into the writes
NODE_DOWN="${NODE_DOWN:-90}"    # seconds a killed node stays down
CLUSTER=scorecard
export KUBECONFIG="$root/.kubeconfig"

# A Kind node that restarts with the default inotify limits brings kube-proxy back
# with "too many open files", which breaks Services on that node. That would be
# scored as a Multigres failure, so refuse to run.
if [ "$(sysctl -n fs.inotify.max_user_instances)" -lt 512 ]; then
  echo "raise fs.inotify.max_user_instances to 512+ (and max_user_watches to 524288+) first" >&2; exit 1
fi

# A full disk or a busy machine fails drills that Multigres would pass. Such a run is void:
# exit 75 and record nothing (nightly.sh then commits nothing).
MIN_FREE_GB="${MIN_FREE_GB:-10}"   # before the run, on / and Docker's data directory
RUN_FREE_GB="${RUN_FREE_GB:-2}"    # during it
MAX_LOAD="${MAX_LOAD:-$(nproc)}"   # 1-min load average before the run
if [ "$(free_gb)" -lt "$MIN_FREE_GB" ]; then
  echo "SKIPPED: $(free_gb) GiB free on the test machine, below $MIN_FREE_GB" >&2; exit 75
fi
if awk -v l="$(cut -d' ' -f1 /proc/loadavg)" -v m="$MAX_LOAD" 'BEGIN {exit !(l >= m)}'; then
  echo "SKIPPED: 1-min load $(cut -d' ' -f1 /proc/loadavg) on the test machine, at or above $MAX_LOAD" >&2; exit 75
fi

# --- which build ----------------------------------------------------------------
# Candidate mode: CANDIDATE=<label>, CANDIDATE_INSTALL=<install.yaml whose operator defaults to
# the candidate's images>, CANDIDATE_IMAGES=<those images, comma-separated>, CANDIDATE_COMMIT=
# <operator commit, for the observer>, LOAD_IMAGES=<local images to load into Kind>. Results go
# to results/candidates/, never into the scorecard.
started="$(date -u +%Y%m%dT%H%M%SZ)"
csv="$root/results/scorecard.csv"
if [ -n "$qualify" ]; then
  build="$CANDIDATE"; csv="$root/results/candidates/scorecard.csv"
  out="$root/results/candidates/${started}_$build"
  mkdir -p "$out"
  cp "$CANDIDATE_INSTALL" "$out/install.yaml"
  commit="${CANDIDATE_COMMIT:?set CANDIDATE_COMMIT}"
  echo "${CANDIDATE_IMAGES:?set CANDIDATE_IMAGES}" | tr ',' '\n' > "$out/image.txt"
else
  rel="$(curl -fsSL https://api.github.com/repos/multigres/multigres-operator/releases/tags/current)"
  commit="$(printf '%s' "$rel" | python3 -c 'import json,re,sys; b=json.load(sys.stdin)["body"]; print(re.search(r"\*\*Commit:\*\* `([0-9a-f]{40})`", b).group(1))')"
  build="${commit:0:8}"
  if [ -z "${FORCE:-}" ] && grep -q ",$build," "$csv" 2>/dev/null; then
    echo "build $build already scored"; exit 0
  fi
  out="$root/results/runs/${started}_$build"
  mkdir -p "$out"
  for a in install.yaml image.txt; do
    curl -fsSL -o "$out/$a" "https://github.com/multigres/multigres-operator/releases/download/current/$a"
  done
  # The release can move between the API call and the download; refuse a mismatch.
  grep -q "$commit" "$out/install.yaml" || { log "install.yaml is not build $build; try again"; exit 1; }
fi
{ echo "build=$build"; echo "commit=$commit"; echo "image=$(head -1 "$out/image.txt")"; echo "started=$started"
  echo "kind=$(kind version | awk '{print $2}')"; echo "drills=$DRILLS"; echo "repeat=$REPEAT"
  if [ -n "$qualify" ]; then
    echo "core_ref=${CORE_REF:-}"; echo "core_sha=${CORE_SHA:-}"; echo "operator_ref=${OPERATOR_REF:-}"
    echo "write_for=$WRITE_FOR"; echo "node_down=$NODE_DOWN"
  fi; } > "$out/build.txt"
log "scoring build $build ($commit)"

# Everything printed from here on is also kept in .run.log (outside results/: it has local
# paths), so a "no space left on device" from any step is seen.
: > "$root/.run.log"
exec > >(tee -a "$root/.run.log") 2> >(tee -a "$root/.run.log" >&2)
csv_rows="$(wc -l < "$csv" 2>/dev/null || echo 0)"
# Void the run if the test environment failed: drop the rows it added and exit 75.
env_check() {
  local why=""
  if grep -qi 'no space left on device' "$root/.run.log"; then why="no space left on device"
  elif kubectl get events -A 2>/dev/null | grep -qi 'no space left on device'; then why="no space left on device (Kubernetes events)"
  elif [ "$(free_gb)" -lt "$RUN_FREE_GB" ]; then why="$(free_gb) GiB free, below $RUN_FREE_GB"
  fi
  [ -n "$why" ] || return 0
  log "VOID: the test environment failed ($why); no rows recorded for build $build"
  echo "void=$why" >> "$out/build.txt"
  if [ "$csv_rows" -gt 0 ]; then head -n "$csv_rows" "$csv" > "$csv.tmp" && mv "$csv.tmp" "$csv"; else rm -f "$csv"; fi
  exit 75
}

cleanup() {
  # Background samplers of a drill that was cut short.
  kill $(jobs -p) 2>/dev/null || true
  if [ -z "${KEEP:-}" ]; then
    kind delete cluster --name $CLUSTER >/dev/null 2>&1 || true
    # The backup files belong to the pods' uid, so remove them from a container.
    docker run --rm -v "$root/.backups:/b" alpine:3.20 rm -rf "/b/$started" "/b/$started-prev" "/b/kind-$started.yaml" "/b/kind-$started-prev.yaml" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

# --- cluster --------------------------------------------------------------------
# Fresh Kind cluster with operator <install.yaml>, the test cluster, the observer and the writer.
# <tag> names the backup directory, so a second cluster in one run gets its own.
bring_up() { # install.yaml tag commit [wal-wrappers]
  local install="$1" tag="$2" obs_commit="$3" wrappers="${4:-}" img p sfx
  kind delete cluster --name $CLUSTER >/dev/null 2>&1 || true
  # A fresh backup directory per run; the pods write it as uid 999.
  backup_dir="$root/.backups/$tag"; mkdir -p "$backup_dir"; chmod 0777 "$backup_dir"
  cp "$here/kind.yaml" "$out/kind.yaml"   # kept with BACKUP_DIR unexpanded: no local paths in results
  sed "s|BACKUP_DIR|$backup_dir|" "$here/kind.yaml" > "$root/.backups/kind-$tag.yaml"
  # MutatingAdmissionPolicy is alpha in Kubernetes 1.33: only the cluster that needs it enables it.
  [ -n "$wrappers" ] && printf '%s
' 'featureGates: {MutatingAdmissionPolicy: true}'     'runtimeConfig: {"admissionregistration.k8s.io/v1alpha1": "true"}' >> "$root/.backups/kind-$tag.yaml"
  kind create cluster --name $CLUSTER --config "$root/.backups/kind-$tag.yaml" --kubeconfig "$KUBECONFIG" >/dev/null
  for img in ${LOAD_IMAGES:-}; do kind load docker-image --name $CLUSTER "$img" >/dev/null; done

  kubectl apply -f "$here/manifests/backup-volume.yaml" >/dev/null
  kubectl apply --server-side -f "$install" >/dev/null
  kubectl wait --for=condition=Available deployment --all -A --timeout=10m >/dev/null
  log "operator ready: $(kubectl -n multigres-operator get deploy multigres-operator-controller-manager -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null)"

  if [ -n "$wrappers" ]; then
    # Before any pooler exists, so every one of them, and every replacement, starts with it.
    for _ in $(seq 1 30); do kubectl apply -f "$here/manifests/wal-wrappers-policy.yaml" >/dev/null 2>&1 && break; sleep 5; done
    kubectl get mutatingadmissionpolicybinding scorecard-wal-command-wrappers >/dev/null || { log "WAL wrappers policy not accepted"; return 1; }
  fi
  kubectl create namespace $ns >/dev/null
  kubectl -n $ns create secret generic multigres-admin-password --from-literal=password="$(openssl rand -hex 16)" >/dev/null
  # Retry: the operator's webhook can refuse the first apply while it starts. Each attempt's
  # output is kept (the second cluster of a run gets its own file).
  sfx="${tag#"$started"}"
  for _ in $(seq 1 30); do kubectl apply -f "$here/manifests/cluster.yaml" >> "$out/cluster-apply$sfx.txt" 2>&1 && break; sleep 10; done
  if ! wait_ready 1500; then
    log "cluster never became Healthy; recording a failed bootstrap"
    kubectl -n $ns get pods -o wide > "$out/bootstrap-pods.txt" 2>&1 || true
    kubectl -n $ns get shard -o yaml > "$out/bootstrap-shard.yaml" 2>&1 || true
    { echo "## kubectl get multigrescluster,shard,pods -A -o wide"; kubectl get multigrescluster,shard,pods -A -o wide 2>&1
      echo "## kubectl get events -A --sort-by=.lastTimestamp | tail -200"; kubectl get events -A --sort-by=.lastTimestamp 2>&1 | tail -200
      echo "## operator log, last 500 lines"; kubectl -n multigres-operator logs deploy/multigres-operator-controller-manager --tail=500 2>&1
      echo "## kubectl get nodes -o wide"; kubectl get nodes -o wide 2>&1
      echo "## kubectl describe nodes | grep -A5 Conditions"; kubectl describe nodes 2>&1 | grep -A5 Conditions
      echo "## df -h"; df -h 2>&1
    } > "$out/bootstrap$sfx-dump.txt" || true
    env_check
    python3 "$root/analysis/score.py" bootstrap-failed "$out" "$csv"
    return 1
  fi
  log "cluster Healthy, primary: $(primary)"
  if [ -n "$wrappers" ]; then
    # Proof the switch took effect: the variable on every pooler, and the WAL executable in
    # archive_command (multipooler converts only at a managed start).
    for p in $(pooler_pods); do
      echo "$p $(kubectl -n $ns get pod "$p" -o jsonpath='{.spec.containers[?(@.name=="multipooler")].env[?(@.name=="MT_WAL_COMMAND_WRAPPERS")].value}' 2>/dev/null) $(archive_program "$p" || true)"
    done > "$out/wal-wrappers-$tag.txt"
    log "WAL wrappers on $tag: $(awk '{print $2"/"$3}' "$out/wal-wrappers-$tag.txt" | sort | uniq -c | tr -s ' ' | paste -sd, -)"
  fi

  if observer_up "$obs_commit" "${obs_commit:0:8}"; then echo "observer=yes" >> "$out/build.txt"; log "observer running (10 s cycle)"
  else echo "observer=no" >> "$out/build.txt"; log "observer could not be built or started; drills run without it"; fi
  env_check

  kubectl apply -f "$here/manifests/writer.yaml" >/dev/null
  kubectl -n $ns wait pod/ackcheck --for=condition=Ready --timeout=5m >/dev/null
  (cd "$root/tools/ackcheck" && kubectl -n $ns cp ackcheck ackcheck:/ackcheck)
  kubectl -n $ns exec ackcheck -- chmod +x /ackcheck
}

bring_up "$out/install.yaml" "$started" "$commit" || exit 1
if [ -n "$qualify" ]; then
  read -r _ p0 _ <<< "$(primary)"
  ( set +e; setup_facts "$p0"; echo "sidecar=$(has_backup_sidecar "$p0" && echo yes || echo no)" ) >> "$out/build.txt"
fi


# --- drills ---------------------------------------------------------------------
drill() { # name repeat
  local name="$1" i="$2" d run pz ppod pnode obs prim t_fault t_back="" deadline wf="$WRITE_FOR" a b uids="" crash=""
  # Two backups and a replica rebuild take longer than a failover.
  [ "$name" = backup-restore ] && wf="${BACKUP_WRITE_FOR:-600}"
  d="$out/$name-$i"; mkdir -p "$d"
  run="${build}-${started}-${name}-${i}"   # unique: ackcheck keys rows by run
  env_check
  if ! wait_ready 900; then log "$name-$i: cluster not ready, skipped"; echo "skipped=not-ready" > "$d/meta.txt"; return 0; fi
  read -r pz ppod pnode <<< "$(primary)"
  { echo "drill=$name"; echo "run=$run"; echo "primary_before=$pz"; echo "primary_pod=$ppod"; echo "primary_node=$pnode"; } > "$d/meta.txt"
  [ -z "$qualify" ] || echo "candidate_mode=yes" >> "$d/meta.txt"

  observe > "$d/shard.log" 2>&1 & obs=$!
  primaries_sampler > "$d/primaries.log" 2>&1 & prim=$!
  if [ -n "$qualify" ]; then case "$name" in upgrade|rollback)
    uid_sampler > "$d/pod-uids.log" 2>&1 & uids=$!
    crash_log_sampler "$d" > /dev/null 2>&1 & crash=$! ;; esac; fi
  kubectl -n $ns exec ackcheck -- sh -c "mkdir -p /tmp/$run; /ackcheck run -run $run -workers 4 -rate 25 -timeout 2s -duration ${wf}s -out /tmp/$run > /tmp/$run/run.log 2>&1 &"
  log "$name-$i: writer started, primary $pz ($ppod on $pnode)"
  sleep "$FAULT_AT"

  t_fault="$(now)"
  case "$name" in
    primary-pod-delete)
      kubectl -n $ns delete pod "$ppod" --wait=false >/dev/null 2>&1 || true ;;
    primary-postgres-crash)
      # SIGKILL the postmaster only; the pod, its containers and the node stay up.
      kubectl -n $ns exec "$ppod" -c postgres -- sh -c 'kill -9 "$(head -1 /var/lib/pooler/pg_data/postmaster.pid)"' >/dev/null 2>&1 || true ;;
    primary-sidecar-kill)
      # Stop the pgctld + postgres sidecar container; the kubelet restarts it in place.
      cid="$(docker exec "$pnode" crictl ps -q --name '^postgres$' --label "io.kubernetes.pod.name=$ppod" 2>/dev/null | head -1)"
      [ -n "$cid" ] && docker exec "$pnode" crictl stop --timeout 0 "$cid" >/dev/null 2>&1 || true
      echo "container=$cid" >> "$d/meta.txt" ;;
    upgrade|rollback)
      # Apply the other build's operator and let it roll the cluster: release N to N+1 and back,
      # under the same writer. Each install carries its own default images, so nothing is pinned.
      echo "from_build=$cur_build" >> "$d/meta.txt"
      echo "images_before=$(pooler_images)" >> "$d/meta.txt"
      if [ -n "$qualify" ]; then
        { echo "archive_program_before=$(archive_program "$ppod" || true)"; echo "wal_wrappers=${PREV_WAL_WRAPPERS:+yes}"; } >> "$d/meta.txt"
        { echo "images_expected=$target_images"; echo "sidecar_expected=$target_sidecar"; } >> "$d/meta.txt"
        echo "sidecar_before=$(has_backup_sidecar "$ppod" && echo yes || echo no)" >> "$d/meta.txt"
        # A backup on this side of the change, restored on the other side (below). Taken on
        # the primary: what is checked here is the repository across versions.
        { set +e; backup_now primary; } 2>> "$d/backup.err" | sed 's/backup_primary_/backup_pre_/g' | tr ' ' '\n' >> "$d/meta.txt"
      fi
      kubectl apply --server-side --force-conflicts -f "$target_install" >/dev/null 2>&1 || log "$name-$i: apply failed"
      kubectl wait --for=condition=Available deployment --all -n multigres-operator --timeout=5m >/dev/null 2>&1 || true
      sleep 30 ;;
    backup-sidecar-kill)
      # The pgBackRest sidecar's process killed on the primary (#876); postgres keeps running.
      { set +e; sidecar_kill "$ppod"; } 2>> "$d/backup.err" | tr ' ' '\n' >> "$d/meta.txt" ;;
    backup-restore)
      # Backup paths under writes: a full backup on a standby, one forced onto the primary,
      # then a standby rebuilt from the repository on a new, empty volume.
      # errexit off inside: a failed step is recorded in meta.txt, it does not end the run.
      { set +e; backup_now standby; backup_now primary; rebuild_replica "$ppod" "$d"; } 2>> "$d/backup.err" | tr ' ' '\n' >> "$d/meta.txt" ;;
    primary-node-kill)
      docker kill "$pnode" >/dev/null 2>&1 || true
      sleep "$NODE_DOWN"
      docker start "$pnode" >/dev/null 2>&1 || true
      t_back="$(now)" ;;
  esac
  { echo "t_fault=$t_fault"; echo "t_steps_end=$(now)"; } >> "$d/meta.txt"
  [ -n "$t_back" ] && echo "t_back=$t_back" >> "$d/meta.txt"
  log "$name-$i: fault done"

  deadline=$(( $(date +%s) + wf + 120 ))
  while [ "$(writer_running "$run")" != no ] && [ "$(date +%s)" -lt "$deadline" ]; do sleep 5; done
  echo "t_writes_end=$(now)" >> "$d/meta.txt"
  kubectl -n $ns exec ackcheck -- /ackcheck verify -run "$run" -out "/tmp/$run" > "$d/verify.json" 2> "$d/verify.err" || log "$name-$i: verify failed"

  # The verdict on "Healthy again": score.py reads this, not only the last shard sample.
  if wait_ready 900; then printf 'healthy_after_end=yes\nt_healthy=%s\n' "$(now)" >> "$d/meta.txt"
  else echo "healthy_after_end=no" >> "$d/meta.txt"; log "$name-$i: not Healthy 15 min after the writes ended"; fi
  sleep 5; kill $obs $prim $uids $crash 2>/dev/null || true
  if [ -n "$qualify" ]; then case "$name" in upgrade|rollback)
    # The operator that drove the change, and what Kubernetes recorded meanwhile.
    kubectl -n multigres-operator logs deploy/multigres-operator-controller-manager --since-time="$(date -u -d "@${t_fault%.*}" +%Y-%m-%dT%H:%M:%SZ)" > "$d/operator.log" 2>&1 || true
    kubectl -n $ns get events --sort-by=.lastTimestamp > "$d/events.txt" 2>&1 || true ;;
  esac; fi
  echo "primary_after=$(primary | awk '{print $1}')" >> "$d/meta.txt"
  case "$name" in upgrade|rollback) echo "images_after=$(pooler_images)" >> "$d/meta.txt" ;; esac
  if [ -n "$qualify" ]; then
    case "$name" in upgrade|rollback)
      { set +e
        pod_rolls "$d/pod-uids.log"
        read -r _ ppod _ <<< "$(primary)"
        echo "sidecar_after=$(has_backup_sidecar "$ppod" && echo yes || echo no)"
        echo "archive_program=$(archive_program "$ppod")"
        # Every pod, not just the primary: a rewind can carry one pod's settings to another.
        echo "archive_programs=$(for p in $(pooler_pods); do archive_program "$p"; done | sort | uniq -c | awk '{print $2":"$1}' | paste -sd, -)"
        # After the writes: a standby rebuilt on an empty volume from a repository the other
        # build wrote to.
        rebuild_replica "$ppod" "$d"
      } 2>> "$d/backup.err" | tr ' ' '\n' >> "$d/meta.txt" ;;
    esac
    if [ -s "$d/rebuild-pod.txt" ]; then
      # The rebuilt standby holds every row of this run that the primary holds.
      read -r _ ppod _ <<< "$(primary)"
      a=""; b=""
      for _ in $(seq 1 12); do
        a="$(run_rows "$ppod" "$run" || true)"; b="$(run_rows "$(cat "$d/rebuild-pod.txt")" "$run" || true)"
        [ -n "$a" ] && [ "$a" = "$b" ] && break; sleep 5
      done
      { echo "rows_primary=$a"; echo "rows_rebuilt=$b"; } >> "$d/meta.txt"
    fi
  fi
  archive_check | tr ' ' '\n' >> "$d/meta.txt"
  archive_scan | tr ' ' '\n' >> "$d/meta.txt"
  echo "t_end=$(now)" >> "$d/meta.txt"
  grep -q '^observer=yes' "$out/build.txt" && observer_history > "$d/observer.json" || true
  env_check
  python3 "$root/analysis/score.py" drill "$d" "$csv" "$build" "$started"
  log "$name-$i: $(tail -1 "$csv")"
}

# Lite delete-and-restore (candidate mode): a Lite cluster next to the distributed one, written
# to, backed up, deleted with its volumes and recreated from the same manifest; the new, empty
# pooler must restore every acknowledged write from the repository. Own namespace; a subshell,
# so `ns` and errexit stay as they were, and a failed step is recorded, never fatal.
lite_drill() {
  local d="$out/lite-delete-restore-1"
  mkdir -p "$d"; echo "drill=lite-delete-restore" > "$d/meta.txt"
  log "lite-delete-restore: start"
  (
    set +e
    ns=multigres-lite
    m() { echo "$1" >> "$d/meta.txt"; }
    up() { # label
      local t0; t0=$(date +%s)
      kubectl apply --server-side -f "$here/manifests/lite.yaml" >/dev/null || { log "lite: $1: apply failed"; m "${1}_healthy_s="; return 1; }
      if kubectl -n $ns wait multigrescluster/lite --for=jsonpath='{.status.phase}'=Healthy --timeout=25m >/dev/null 2>&1; then
        m "${1}_healthy_s=$(( $(date +%s) - t0 ))"; log "lite: $1: Healthy after $(( $(date +%s) - t0 )) s"
      else
        m "${1}_healthy_s="; log "lite: $1: not Healthy after 25 min"
        kubectl -n $ns get pods -o wide > "$d/$1-pods.txt" 2>&1
        kubectl -n $ns get events --sort-by=.lastTimestamp > "$d/$1-events.txt" 2>&1
        return 1
      fi
    }
    lite_pod() { kubectl -n $ns get pods --no-headers -o custom-columns=N:.metadata.name 2>/dev/null | grep -e '-inf-pool-' | head -1; }

    mkdir -p "$backup_dir/lite"; chmod 0777 "$backup_dir/lite"
    kubectl apply -f "$here/manifests/lite-backup-volume.yaml" >/dev/null
    kubectl create namespace $ns >/dev/null
    kubectl -n $ns create secret generic multigres-admin-password --from-literal=password="$(openssl rand -hex 16)" >/dev/null
    up created || exit 0
    pod="$(lite_pod)"; m "pod=$pod"
    uid_before="$(kubectl -n $ns get multigrescluster lite -o jsonpath='{.metadata.uid}')"
    pvc_before="$(kubectl -n $ns get pvc --no-headers -o custom-columns=U:.metadata.uid 2>/dev/null | sort | paste -sd, -)"
    gw="$(kubectl -n $ns get svc --no-headers -o custom-columns=N:.metadata.name 2>/dev/null | grep -E '^lite-.*multigateway$' | head -1)"
    MULTIADMIN="$(kubectl -n $ns get deploy --no-headers -o custom-columns=N:.metadata.name 2>/dev/null | grep -E '^lite-.*multiadmin$' | head -1)"
    export MULTIADMIN
    m "gateway=${gw:-none}"
    log "lite: pod $pod, gateway ${gw:-none}, multiadmin ${MULTIADMIN:-none}"
    [ -n "$gw" ] || exit 0

    sed -e "s|namespace: multigres-demo|namespace: $ns|" -e "s|@demo-multigateway:|@$gw:|" "$here/manifests/writer.yaml" | kubectl apply -f - >/dev/null
    kubectl -n $ns wait pod/ackcheck --for=condition=Ready --timeout=5m >/dev/null
    (cd "$root/tools/ackcheck" && kubectl -n $ns cp ackcheck ackcheck:/ackcheck) && kubectl -n $ns exec ackcheck -- chmod +x /ackcheck
    run="${build}-${started}-lite"
    wf="${LITE_WRITE_FOR:-300}"
    kubectl -n $ns exec ackcheck -- sh -c "mkdir -p /tmp/$run; /ackcheck run -run $run -workers 4 -rate 25 -timeout 2s -duration ${wf}s -out /tmp/$run > /tmp/$run/run.log 2>&1 &"
    log "lite: writer started (${wf} s)"
    sleep $(( wf / 3 ))
    if [ -n "$MULTIADMIN" ]; then
      backup_now standby 2>> "$d/backup.err" | sed 's/backup_standby_/backup_/g' | tr ' ' '\n' >> "$d/meta.txt"
    else
      m "backup_ok=no"; m "backup_role=no-multiadmin"
    fi
    deadline=$(( $(date +%s) + wf + 120 ))
    while [ "$(writer_running "$run")" != no ] && [ "$(date +%s)" -lt "$deadline" ]; do sleep 5; done
    m "t_writes_end=$(now)"
    kubectl -n $ns exec ackcheck -- /ackcheck verify -run "$run" -out "/tmp/$run" > "$d/verify-before.json" 2> "$d/verify-before.err"

    # The writes after the backup exist only in WAL: switch segments and wait for the archive.
    seg="$(psql_on "$pod" "select pg_walfile_name(pg_current_wal_lsn())")"; psql_on "$pod" "select pg_switch_wal()" >/dev/null
    archived=no
    for _ in $(seq 1 120); do
      last="$(psql_on "$pod" "select coalesce(last_archived_wal,'') from pg_stat_archiver")"
      if [ -n "$seg" ] && [ -n "$last" ] && [[ "$last" != *.partial ]] && [[ ! "$last" < "$seg" ]]; then archived=yes; break; fi
      sleep 1
    done
    m "last_wal_archived=$archived"; log "lite: last WAL segment archived: $archived"

    log "lite: deleting the cluster and its volumes"
    kubectl -n $ns delete multigrescluster lite --wait=true --timeout=15m >/dev/null 2>&1 || log "lite: delete did not finish in 15 min"
    left=""
    for _ in $(seq 1 120); do
      left="$(kubectl -n $ns get pvc --no-headers 2>/dev/null | grep -c . || true)"
      [ "$left" = 0 ] && break; sleep 5
    done
    m "pvcs_left_after_delete=$left"
    up restored || { m "restore_ok=no"; exit 0; }
    m "restore_ok=yes"
    m "uid_changed=$([ "$(kubectl -n $ns get multigrescluster lite -o jsonpath='{.metadata.uid}')" != "$uid_before" ] && echo yes || echo no)"
    pvc_after="$(kubectl -n $ns get pvc --no-headers -o custom-columns=U:.metadata.uid 2>/dev/null | sort | paste -sd, -)"
    m "pvcs_new=$([ -n "$pvc_after" ] && [ "$pvc_after" != "$pvc_before" ] && echo yes || echo no)"
    kubectl -n $ns exec ackcheck -- /ackcheck verify -run "$run" -out "/tmp/$run" > "$d/verify.json" 2> "$d/verify.err"
    kubectl -n $ns logs "$(lite_pod)" --all-containers --prefix 2>/dev/null | grep -i restor | head -200 > "$d/restore.log"
    m "restore_logged=$(grep -qi 'restoring from backup' "$d/restore.log" && echo yes || echo no)"
    kubectl -n $ns delete multigrescluster lite --wait=true --timeout=15m >/dev/null 2>&1
    kubectl delete namespace $ns --wait=false >/dev/null 2>&1
  ) || true
  echo "t_end=$(now)" >> "$d/meta.txt"
  env_check
  python3 "$root/analysis/score.py" drill "$d" "$csv" "$build" "$started" || true
  log "lite-delete-restore: $(tail -1 "$csv")"
}

for name in $DRILLS; do
  if [ "$name" = lite-delete-restore ]; then lite_drill; continue; fi
  for i in $(seq 1 "$REPEAT"); do drill "$name" "$i"; done
done

# --- upgrade and rollback ---------------------------------------------------------
# From an earlier scored build to this one and back, under writes: the same release N -> N+1 ->
# N sequence a maintainer runs before shipping. Nightly: the most recent run directory. Candidate
# mode: the last build in the scorecard, the newest `current` release that was scored.
prev_install="${PREV_INSTALL:-}"
if [ -z "$prev_install" ] && [ -n "$qualify" ]; then
  prev_build="$(tail -n +2 "$root/results/scorecard.csv" 2>/dev/null | awk -F, '$2 != "" && $4 != "bootstrap" {b=$2} END {print b}' || true)"
  [ -n "$prev_build" ] && prev_install="$(ls -t "$root"/results/runs/*_"$prev_build"/install.yaml 2>/dev/null | head -1 || true)"
elif [ -z "$prev_install" ]; then
  prev_install="$(ls -t "$root"/results/runs/*/install.yaml 2>/dev/null | grep -v "_$build/" | head -1 || true)"
fi
if [ -z "${SKIP_UPGRADE:-}" ] && [ -n "$prev_install" ]; then
  prev_build="$(basename "$(dirname "$prev_install")" | sed 's/.*_//')"
  prev_commit="$(grep -o 'multigres-operator:[0-9a-f]\{40\}' "$prev_install" | head -1 | cut -d: -f2)"
  log "upgrade drill: $prev_build -> $build -> $prev_build"
  [ -n "${PREV_WAL_WRAPPERS:-}" ] && echo "prev_wal_wrappers=yes" >> "$out/build.txt"
  if bring_up "$prev_install" "$started-prev" "$prev_commit" "${PREV_WAL_WRAPPERS:-}"; then
    # The images each side should end on: the candidate's after the upgrade, release N's after
    # the rollback.
    prev_images="$(pooler_images)"
    read -r _ p0 _ <<< "$(primary)"
    prev_sidecar="$(has_backup_sidecar "$p0" && echo yes || echo no)"
    cand_sidecar="$(sed -n 's/^sidecar=//p' "$out/build.txt" | head -1)"
    expected="$(echo "${CANDIDATE_IMAGES:-}" | tr ',' '\n' | sed 's/@sha256:.*//' | grep -e multigres -e pgctld | sort -u | paste -sd, - || true)"
    cur_build=$prev_build; target_install="$out/install.yaml"; target_images="$expected"; target_sidecar="$cand_sidecar"; WRITE_FOR=${UPGRADE_WRITE_FOR:-480} drill upgrade 1
    cur_build=$build; target_install="$prev_install"; target_images="$prev_images"; target_sidecar="$prev_sidecar"; WRITE_FOR=${UPGRADE_WRITE_FOR:-480} drill rollback 1
  else
    log "upgrade drill: the previous build $prev_build did not come up; skipped"
  fi
fi

env_check
[ -n "$qualify" ] || python3 "$root/analysis/page.py" "$csv" "$root/docs/index.html"
log "done: build $build"
