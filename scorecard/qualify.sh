#!/usr/bin/env bash
# Qualify an unreleased pair of Multigres and operator changes on Kind, the way a
# dev-cluster qualification is run by hand: from the newest scored release to the
# candidate and back under writes, plus failover, backup, restore, pgBackRest sidecar
# and Lite drills on the candidate. Writes a markdown report.
#
#   scorecard/qualify.sh [options] <multigres PR or full commit> <operator PR or full commit>
#   scorecard/qualify.sh 1755 876
#   scorecard/qualify.sh --wal-wrappers --upgrade-only 1755 876
#
#   --wal-wrappers   release N runs with its WAL executables enabled (multigres#1740's
#                    --wal-command-wrappers, as MT_WAL_COMMAND_WRAPPERS=true on every multipooler)
#   --upgrade-only   only the upgrade and rollback, not the drills on the candidate
#
# Builds three images locally (multigres, pgctld, operator), renders the operator's
# install.yaml with them as its default images, runs scorecard/run.sh in candidate mode,
# and writes results/candidates/<run>/qualification.md. Needs docker, kind, kubectl, git, python3.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
. "$here/lib.sh"
usage() { sed -n 2,17p "$0" >&2; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --wal-wrappers) export PREV_WAL_WRAPPERS=1; shift ;;
    --upgrade-only) export DRILLS=" "; shift ;;
    -*) usage ;;
    *) break ;;
  esac
done
[ $# -eq 2 ] || usage

work="$root/.qualify"; mkdir -p "$work"

# Check out a PR number or a full commit of a GitHub repository into <dir>. (GitHub serves
# unadvertised commits by full SHA only.)
checkout() { # repo ref dir
  local repo="$1" ref="$2" dir="$3"
  [[ "$ref" =~ ^[0-9]+$ || "$ref" =~ ^[0-9a-f]{40}$ ]] || { echo "$repo: give a PR number or a full 40-character commit, not $ref" >&2; return 1; }
  [ -d "$dir/.git" ] || git clone -q --filter=blob:none "https://github.com/$repo" "$dir"
  if [[ "$ref" =~ ^[0-9]+$ ]]; then
    git -C "$dir" fetch -q origin "pull/$ref/head"
  else
    git -C "$dir" fetch -q origin "$ref"
  fi
  git -C "$dir" checkout -q --detach FETCH_HEAD
  git -C "$dir" rev-parse HEAD
}

core_sha="$(checkout multigres/multigres "$1" "$work/multigres")"
op_sha="$(checkout multigres/multigres-operator "$2" "$work/multigres-operator")"
tag="q-${core_sha:0:8}-${op_sha:0:8}"
echo "multigres $core_sha, operator $op_sha" >&2

# Images. multigres serves multipooler, multiorch, multigateway, multiadmin and, through the
# operator's default, the pgBackRest sidecar.
mg="local/multigres:$tag"; pg="local/pgctld:$tag"; op="local/multigres-operator:$tag"
docker image inspect "$mg" >/dev/null 2>&1 || docker build -q -t "$mg" "$work/multigres" >/dev/null
docker image inspect "$pg" >/dev/null 2>&1 || docker build -q -f "$work/multigres/Dockerfile.pgctld" -t "$pg" "$work/multigres" >/dev/null
# The operator's Dockerfile cross-compiles with FROM --platform=$BUILDPLATFORM, which only
# BuildKit fills in: build a copy without it, for this machine's architecture.
if ! docker image inspect "$op" >/dev/null 2>&1; then
  ctx="$(mktemp -d)"; cp -r "$work/multigres-operator/." "$ctx/"
  sed -i 's/^FROM --platform=[$]BUILDPLATFORM /FROM /' "$ctx/Dockerfile"
  arch="$(uname -m)"; case "$arch" in x86_64) arch=amd64 ;; aarch64) arch=arm64 ;; esac
  docker build -q --build-arg TARGETOS=linux --build-arg TARGETARCH="$arch" \
    --build-arg VERSION="${op_sha:0:8}" --build-arg GIT_COMMIT="$op_sha" -t "$op" "$ctx" >/dev/null
  rm -rf "$ctx"
fi

# The operator's install.yaml with its controller image set to the local build, rendered from a
# copy so the checkout stays clean; then its default data-plane images set to the candidate's.
render="$(mktemp -d)"; trap 'rm -rf "$render"' EXIT
cp -r "$work/multigres-operator/." "$render/"
docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -e GOPATH=/tmp/go -e GOCACHE=/tmp/cache -v "$render:/src" -w /src -e GOFLAGS=-buildvcs=false golang:1.26 sh -c "
  GOBIN=/tmp/bin go install sigs.k8s.io/kustomize/kustomize/v5@v5.6.0 >/dev/null 2>&1 &&
  (cd config/manager && /tmp/bin/kustomize edit set image controller=$op) &&
  (cd config/gc && /tmp/bin/kustomize edit set image controller=$op) &&
  /tmp/bin/kustomize build config/default > /src/qualify-install.yaml"
install_with_default_images "$render/qualify-install.yaml" "$mg" "$pg" > "$work/install-$tag.yaml"

rc=0
CANDIDATE="$tag" CANDIDATE_INSTALL="$work/install-$tag.yaml" CANDIDATE_COMMIT="$op_sha" \
  CANDIDATE_IMAGES="$mg,$pg" LOAD_IMAGES="$op $mg $pg" \
  CORE_REF="$1" CORE_SHA="$core_sha" OPERATOR_REF="$2" \
  bash "$here/run.sh" || rc=$?

# A report even when the run stopped early: it lists what ran and what did not.
run_dir="$(ls -td "$root"/results/candidates/*_"$tag" 2>/dev/null | head -1 || true)"
[ -n "$run_dir" ] || { echo "no run directory; run.sh exited $rc" >&2; exit 1; }
python3 "$root/analysis/qualification.py" "$run_dir" "$root/results/candidates/scorecard.csv" > "$run_dir/qualification.md"
[ "$rc" = 0 ] || echo "run.sh exited $rc; the report covers the steps that ran" >&2
echo "$run_dir/qualification.md"
exit "$rc"
