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
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
. "$here/lib.sh"

DRILLS="${DRILLS:-primary-pod-delete primary-postgres-crash primary-sidecar-kill primary-node-kill}"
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

# --- which build ----------------------------------------------------------------
rel="$(curl -fsSL https://api.github.com/repos/multigres/multigres-operator/releases/tags/current)"
commit="$(printf '%s' "$rel" | python3 -c 'import json,re,sys; b=json.load(sys.stdin)["body"]; print(re.search(r"\*\*Commit:\*\* `([0-9a-f]{40})`", b).group(1))')"
build="${commit:0:8}"
if [ -z "${FORCE:-}" ] && grep -q ",$build," "$root/results/scorecard.csv" 2>/dev/null; then
  echo "build $build already scored"; exit 0
fi
started="$(date -u +%Y%m%dT%H%M%SZ)"
out="$root/results/runs/${started}_$build"
mkdir -p "$out"
for a in install.yaml image.txt; do
  curl -fsSL -o "$out/$a" "https://github.com/multigres/multigres-operator/releases/download/current/$a"
done
# The release can move between the API call and the download; refuse a mismatch.
grep -q "$commit" "$out/install.yaml" || { log "install.yaml is not build $build; try again"; exit 1; }
{ echo "build=$build"; echo "commit=$commit"; echo "image=$(head -1 "$out/image.txt")"; echo "started=$started"
  echo "kind=$(kind version | awk '{print $2}')"; echo "drills=$DRILLS"; echo "repeat=$REPEAT"; } > "$out/build.txt"
log "scoring build $build ($commit)"

cleanup() {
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
bring_up() { # install.yaml tag commit
  local install="$1" tag="$2" obs_commit="$3"
  kind delete cluster --name $CLUSTER >/dev/null 2>&1 || true
  # A fresh backup directory per run; the pods write it as uid 999.
  backup_dir="$root/.backups/$tag"; mkdir -p "$backup_dir"; chmod 0777 "$backup_dir"
  cp "$here/kind.yaml" "$out/kind.yaml"   # kept with BACKUP_DIR unexpanded: no local paths in results
  sed "s|BACKUP_DIR|$backup_dir|" "$here/kind.yaml" > "$root/.backups/kind-$tag.yaml"
  kind create cluster --name $CLUSTER --config "$root/.backups/kind-$tag.yaml" --kubeconfig "$KUBECONFIG" >/dev/null

  kubectl apply -f "$here/manifests/backup-volume.yaml" >/dev/null
  kubectl apply --server-side -f "$install" >/dev/null
  kubectl wait --for=condition=Available deployment --all -A --timeout=10m >/dev/null
  log "operator ready: $(kubectl get deploy -A -o jsonpath='{range .items[*]}{.spec.template.spec.containers[0].image}{"\n"}{end}' | grep -i multigres | head -1)"

  kubectl create namespace $ns >/dev/null
  kubectl -n $ns create secret generic multigres-admin-password --from-literal=password="$(openssl rand -hex 16)" >/dev/null
  # Retry: the operator's webhook can refuse the first apply while it starts.
  for _ in $(seq 1 30); do kubectl apply -f "$here/manifests/cluster.yaml" >/dev/null 2>&1 && break; sleep 10; done
  if ! wait_ready 1500; then
    log "cluster never became Healthy; recording a failed bootstrap"
    kubectl -n $ns get pods -o wide > "$out/bootstrap-pods.txt" 2>&1 || true
    kubectl -n $ns get shard -o yaml > "$out/bootstrap-shard.yaml" 2>&1 || true
    python3 "$root/analysis/score.py" bootstrap-failed "$out" "$root/results/scorecard.csv"
    return 1
  fi
  log "cluster Healthy, primary: $(primary)"

  if observer_up "$obs_commit" "${obs_commit:0:8}"; then echo "observer=yes" >> "$out/build.txt"; log "observer running (10 s cycle)"
  else echo "observer=no" >> "$out/build.txt"; log "observer could not be built or started; drills run without it"; fi

  kubectl apply -f "$here/manifests/writer.yaml" >/dev/null
  kubectl -n $ns wait pod/ackcheck --for=condition=Ready --timeout=5m >/dev/null
  (cd "$root/tools/ackcheck" && kubectl -n $ns cp ackcheck ackcheck:/ackcheck)
  kubectl -n $ns exec ackcheck -- chmod +x /ackcheck
}

bring_up "$out/install.yaml" "$started" "$commit" || exit 1


# --- drills ---------------------------------------------------------------------
drill() { # name repeat
  local name="$1" i="$2" d run pz ppod pnode obs prim t_fault t_back="" deadline
  d="$out/$name-$i"; mkdir -p "$d"
  run="${build}-${started}-${name}-${i}"   # unique: ackcheck keys rows by run
  if ! wait_ready 900; then log "$name-$i: cluster not ready, skipped"; echo "skipped=not-ready" > "$d/meta.txt"; return 0; fi
  read -r pz ppod pnode <<< "$(primary)"
  { echo "drill=$name"; echo "run=$run"; echo "primary_before=$pz"; echo "primary_pod=$ppod"; echo "primary_node=$pnode"; } > "$d/meta.txt"

  observe > "$d/shard.log" 2>&1 & obs=$!
  primaries_sampler > "$d/primaries.log" 2>&1 & prim=$!
  kubectl -n $ns exec ackcheck -- sh -c "mkdir -p /tmp/$run; /ackcheck run -run $run -workers 4 -rate 25 -timeout 2s -duration ${WRITE_FOR}s -out /tmp/$run > /tmp/$run/run.log 2>&1 &"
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
      # under the same writer.
      echo "from_build=$cur_build" >> "$d/meta.txt"
      echo "images_before=$(pooler_images)" >> "$d/meta.txt"
      kubectl apply --server-side --force-conflicts -f "$target_install" >/dev/null 2>&1 || log "$name-$i: apply failed"
      kubectl wait --for=condition=Available deployment --all -n multigres-operator --timeout=5m >/dev/null 2>&1 || true
      sleep 30 ;;
    primary-node-kill)
      docker kill "$pnode" >/dev/null 2>&1 || true
      sleep "$NODE_DOWN"
      docker start "$pnode" >/dev/null 2>&1 || true
      t_back="$(now)" ;;
  esac
  echo "t_fault=$t_fault" >> "$d/meta.txt"
  [ -n "$t_back" ] && echo "t_back=$t_back" >> "$d/meta.txt"
  log "$name-$i: fault done"

  deadline=$(( $(date +%s) + WRITE_FOR + 120 ))
  while [ "$(writer_running "$run")" != no ] && [ "$(date +%s)" -lt "$deadline" ]; do sleep 5; done
  kubectl -n $ns exec ackcheck -- /ackcheck verify -run "$run" -out "/tmp/$run" > "$d/verify.json" 2> "$d/verify.err" || log "$name-$i: verify failed"

  wait_ready 900 || log "$name-$i: not Healthy 15 min after the writes ended"
  sleep 5; kill $obs $prim 2>/dev/null || true
  echo "primary_after=$(primary | awk '{print $1}')" >> "$d/meta.txt"
  case "$name" in upgrade|rollback) echo "images_after=$(pooler_images)" >> "$d/meta.txt" ;; esac
  archive_check | tr ' ' '\n' >> "$d/meta.txt"
  archive_scan | tr ' ' '\n' >> "$d/meta.txt"
  echo "t_end=$(now)" >> "$d/meta.txt"
  grep -q '^observer=yes' "$out/build.txt" && observer_history > "$d/observer.json" || true
  python3 "$root/analysis/score.py" drill "$d" "$root/results/scorecard.csv" "$build" "$started"
  log "$name-$i: $(tail -1 "$root/results/scorecard.csv")"
}

for name in $DRILLS; do
  for i in $(seq 1 "$REPEAT"); do drill "$name" "$i"; done
done

# --- upgrade and rollback ---------------------------------------------------------
# From the most recent earlier build that was scored (its install.yaml is kept in its run
# directory) to this one and back, under writes: the same release N -> N+1 -> N sequence a
# maintainer runs before shipping, re-run against every new build.
prev_install="${PREV_INSTALL:-}"; [ -n "$prev_install" ] || prev_install="$(ls -t "$root"/results/runs/*/install.yaml 2>/dev/null | grep -v "_$build/" | head -1 || true)"
if [ -z "${SKIP_UPGRADE:-}" ] && [ -n "$prev_install" ]; then
  prev_build="$(basename "$(dirname "$prev_install")" | sed 's/.*_//')"
  prev_commit="$(grep -o 'multigres-operator:[0-9a-f]\{40\}' "$prev_install" | head -1 | cut -d: -f2)"
  log "upgrade drill: $prev_build -> $build -> $prev_build"
  if bring_up "$prev_install" "$started-prev" "$prev_commit"; then
    cur_build=$prev_build; target_install="$out/install.yaml"; WRITE_FOR=${UPGRADE_WRITE_FOR:-480} drill upgrade 1
    cur_build=$build; target_install="$prev_install"; WRITE_FOR=${UPGRADE_WRITE_FOR:-480} drill rollback 1
  else
    log "upgrade drill: the previous build $prev_build did not come up; skipped"
  fi
fi

python3 "$root/analysis/page.py" "$root/results/scorecard.csv" "$root/docs/index.html"
log "done: build $build"
