#!/usr/bin/env bash
# Test 06: reconcile the Biohazard substitution patch through a rollout and Git revert.
# The seeded repo excludes cilium.io/v2 documents: k8s-ir refuses them outside eBPF mode.
# The repo is served over loopback http:// because the flux CLI rejects git:// URLs.
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh" # shared helpers

if [[ "${K8S_IR_HAVE_FLUX:-0}" != "1" ]]; then # capability guard
  log "SKIP 06-flux-reconcile: set K8S_IR_HAVE_FLUX=1 to run the Flux reconcile test"
  exit 0 # clean skip
fi

FLUX_VERSION="2.10.2" # matches the repo mise pin
FLUX_SHA256="bb8d4e122bbd22224ecbbd519e0ef65d74e2468410f4293ad56926d1db769544" # upstream pin, linux amd64
CURL_RETRY=(--location --retry 10 --retry-delay 2) # retry transient download failures
# Controller executable layers match flux install --export v2.10.2 (upstream MODULE.bazel).
CONTROLLER_NAMES=(source-controller source-watcher kustomize-controller helm-controller) # upstream order
CONTROLLER_PIDS=() # running controller processes
HTTP_SERVER_PID="" # loopback git http server pid

# Print the pinned digest for one controller name.
controller_sha256() {
  case "$1" in
    source-controller) echo "fa70bc5955ec440ac3d6ca5d13c45160095a850098276f7ab2a66edaf310e5f6" ;;
    source-watcher) echo "3638dfa6ecb1dd226a68a376d20a93d95de741d04770215539f6cdda0c9a180b" ;;
    kustomize-controller) echo "30cdbd67a12291a352f2c57e3cdc4ff24cdb9442d36af55c4fa20ca8bee60e79" ;;
    helm-controller) echo "9abb3f49be03040f5f705c1a32e790c94e114b7c5cf2a05272ff3c35d0299a2f" ;;
    *) die "unknown controller: $1" ;;
  esac
}

# Stop controllers, the git server and the mock API; dump state on failure.
cleanup() {
  local status=$? # test exit status
  if ((status != 0)); then
    if [[ -n "$HTTP_SERVER_PID" ]]; then
      k get kustomizations -A -o yaml >"$DUMP_DIR/flux-kustomizations.yaml" || true
    fi
    dump_state || true # keep state for artifacts
  fi
  local pid # controller pid
  for pid in "${CONTROLLER_PIDS[@]:-}"; do
    [[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true # stop controllers
  done
  [[ -z "$HTTP_SERVER_PID" ]] || kill "$HTTP_SERVER_PID" 2>/dev/null || true # stop the git server
  server_stop # stop the mock API
}
FLUX_BIN_DIR="$WORK_DIR/flux-bin" # pinned controller and CLI binaries
mkdir -p "$FLUX_BIN_DIR" # binary dir

# Download the pinned flux CLI once.
if [[ ! -x "$FLUX_BIN_DIR/flux" ]]; then # first run
  curl -fsS "${CURL_RETRY[@]}" -o "$WORK_DIR/flux.tar.gz" "https://github.com/fluxcd/flux2/releases/download/v$FLUX_VERSION/flux_${FLUX_VERSION}_linux_amd64.tar.gz" # pinned release
  verify_sha256 "$WORK_DIR/flux.tar.gz" "$FLUX_SHA256" # integrity check
  tar -xzf "$WORK_DIR/flux.tar.gz" -C "$FLUX_BIN_DIR" flux # extract the CLI
  chmod +x "$FLUX_BIN_DIR/flux"
fi

# Download each pinned controller layer once.
for name in "${CONTROLLER_NAMES[@]}"; do
  [[ -x "$FLUX_BIN_DIR/$name" ]] && continue # already fetched
  digest="$(controller_sha256 "$name")" # pinned layer digest
  # Anonymous GHCR token; the pull scope is read-only.
  token="$(curl -fsS "${CURL_RETRY[@]}" "https://ghcr.io/token?service=ghcr.io&scope=repository:fluxcd/$name:pull" | yq eval '.token' -)"
  curl -fsS "${CURL_RETRY[@]}" -H "Authorization: Bearer $token" -o "$WORK_DIR/$name.tar.gz" "https://ghcr.io/v2/fluxcd/$name/blobs/sha256:$digest" # pinned blob
  verify_sha256 "$WORK_DIR/$name.tar.gz" "$digest" # integrity check
  tmp="$(mktemp -d)" # extract outside the target
  tar -xzf "$WORK_DIR/$name.tar.gz" -C "$tmp"
  mv "$tmp/usr/local/bin/$name" "$FLUX_BIN_DIR/$name" # move the executable
  chmod +x "$FLUX_BIN_DIR/$name"
  rm -rf "$tmp"
done

if [[ "${1:-}" == --tools-only ]]; then exit 0; fi

trap cleanup EXIT
need kubectl
need git
need python3
need yq
if [[ -n "${BIOHAZARD_VM:-}" ]]; then
  # Only the offline guest may supply a cluster. Never use a host context.
  grep -qw "bench=$BIOHAZARD_VM" /proc/cmdline || die "Expected disposable comparison guest"
  KUBECONFIG_FILE="$KUBECONFIG"
  mkdir -p "$LOG_DIR" "$DUMP_DIR"
else
  ensure_build
  ensure_catalog
  server_start "$(network_for_workload)" 1
fi

export KUBECONFIG="$KUBECONFIG_FILE" # controllers read the kubeconfig env var
export RUNTIME_NAMESPACE="flux-system" # matches the upstream controller setup

# Bootstrap: flux install --export emits all manifests; keep only the CRDs.
"$FLUX_BIN_DIR/flux" install --export --components-extra=source-watcher >"$WORK_DIR/flux-install.yaml" # full export
awk 'BEGIN { RS = "\n---\n" } /\nkind: CustomResourceDefinition\n/ { print "---\n" $0 "\n" }' "$WORK_DIR/flux-install.yaml" >"$WORK_DIR/flux-crds.yaml" # CRD documents only
{
  echo "apiVersion: v1"
  echo "kind: Namespace"
  echo "metadata:"
  echo "  name: flux-system"
  cat "$WORK_DIR/flux-crds.yaml"
} | k create --validate=false -f - # namespace plus CRDs

# Start the four controllers as plain local processes, as upstream gitops.py does.
start_controller() {
  local name="$1" # controller name
  local args=("--metrics-addr=0" "--health-addr=0" "--enable-leader-election=false" "--log-level=info") # quiet flags
  if [[ "$name" == source-* ]]; then # source controllers keep artifacts
    mkdir -p "$WORK_DIR/flux/$name" # storage dir
    local port # loopback storage endpoint
    if [[ "$name" == source-controller ]]; then
      port="$(free_port 21000 21499)"
    else
      port="$(free_port 21500 21999)"
    fi
    args+=("--storage-path=$WORK_DIR/flux/$name" "--storage-addr=127.0.0.1:$port" "--storage-adv-addr=127.0.0.1:$port")
  fi
  if [[ "$name" == "kustomize-controller" || "$name" == "helm-controller" ]]; then # upstream feature gate
    args+=("--feature-gates=ExternalArtifact=true")
  fi
  GOMAXPROCS=2 KUBE_FEATURE_WatchListClient=false "$FLUX_BIN_DIR/$name" "${args[@]}" >"$LOG_DIR/flux-$name.log" 2>&1 & # run
  CONTROLLER_PIDS+=("$!") # remember for cleanup
}
for name in "${CONTROLLER_NAMES[@]}"; do
  start_controller "$name"
done

# Seed a local bare git repo from the live profile, minus cilium.io/v2 documents.
git_dir="$WORK_DIR/git" # repo root
rm -rf "$git_dir" # start fresh
mkdir -p "$git_dir/work"
cp -R "$PROFILE_DIR" "$git_dir/work/integration" # seed from the profile
rm "$git_dir/work/integration/apps/canary/netpol.yaml" # k8s-ir refuses cilium.io/v2 writes here
awk '!/- netpol\.yaml$/ { print }' "$git_dir/work/integration/apps/canary/kustomization.yaml" >"$git_dir/work/integration/apps/canary/kustomization.yaml.tmp" # drop the resource line
mv "$git_dir/work/integration/apps/canary/kustomization.yaml.tmp" "$git_dir/work/integration/apps/canary/kustomization.yaml" # keep the edit
# Apply the real global substitution patch to a child with disposable namespace-local vars.
root="$git_dir/work/integration/flux"
app="$git_dir/work/integration/apps/canary"
cp "$HARNESS_DIR/fixtures/flux-canary.yaml" "$root/canary.yaml"
yq -i '.resources = ["../config", "canary.yaml"]' "$root/kustomization.yaml"
# Changing the template annotation rolls the Pod so the mounted page is fresh.
yq -i '.spec.template.metadata.annotations.version = "${CANARY_VERSION}"' "$app/deployment.yaml"
yq -i '.data."index.html" += "${CLUSTER_NAME}/${CANARY_VERSION}"' "$app/configmap.yaml"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
git -C "$git_dir/work" init --quiet --initial-branch=main # branch main
git -C "$git_dir/work" add -A
git -C "$git_dir/work" -c user.name=Integration -c user.email=integration@example.test commit --quiet -m "seed integration profile" # local identity only
git init --quiet --bare --initial-branch=main "$git_dir/repo.git" # bare target
git -C "$git_dir/work" push --quiet "$git_dir/repo.git" main # publish
rev="main@sha1:$(git -C "$git_dir/work" rev-parse HEAD)" # revision Flux must apply

# Serve the bare repo read-only over loopback http:// with git http-backend.
# The flux CLI only accepts ssh/http/https source URLs, exactly as upstream gitops.py does.
python3 "$(dirname "${BASH_SOURCE[0]}")/../git-http-server.py" "$git_dir" >"$LOG_DIR/git-http.log" 2>&1 & # loopback only
HTTP_SERVER_PID=$! # remember the server pid
http_port="" # bound port from the first stdout line
for i in $(seq 1 100); do # wait up to ~10s for the port line
  http_port="$(head -n 1 "$LOG_DIR/git-http.log" 2>/dev/null || true)" # read the port
  [[ -n "$http_port" ]] && break # port captured
  kill -0 "$HTTP_SERVER_PID" 2>/dev/null || die "git http server exited early; see $LOG_DIR/git-http.log" # crash check
  sleep 0.1
done
[[ -n "$http_port" ]] || die "git http server did not publish a port" # no port means failure
# Prove the repo is servable before Flux ever asks for it.
git ls-remote "http://127.0.0.1:$http_port/repo.git" >/dev/null || die "git http server does not serve repo.git" # preflight

# Create the source and the root Kustomization, as upstream bootstraps them.
source_yaml="$("$FLUX_BIN_DIR/flux" create source git flux-system --url="http://127.0.0.1:$http_port/repo.git" --branch=main --export)" # GitRepository
# Add the upstream timeout so a bad fetch fails fast instead of waiting for the default.
source_yaml="$(printf '%s\n' "$source_yaml" | awk '!done && $0 == "spec:" { print; print "  timeout: 15s"; done=1; next } { print }')" # timeout 15s
ks_yaml="$("$FLUX_BIN_DIR/flux" create ks flux-system --export --prune --source=GitRepository/flux-system --path=integration/flux)" # root Kustomization
patch="$(yq -e -o=json -I=0 'select(.metadata.name == "0-biohazard-config") |
  .spec.patches[] | select(.target.labelSelector == "substitution.flux.home.arpa/disabled notin (true)")' \
  "$REPO_ROOT/kube/clusters/biohazard/flux/flux-repo.yaml")"
ks_yaml="$(PATCH="$patch" yq '.spec.patches = [env(PATCH)]' <<<"$ks_yaml")"
printf '%s\n---\n%s\n' "$source_yaml" "$ks_yaml" | k create --validate=false -f -

wait_sync() {
  local pid namespace="$1" name="$2" expected="$3" status="" deadline=$((SECONDS + 100))
  while ((SECONDS < deadline)); do
    for pid in "${CONTROLLER_PIDS[@]}"; do
      kill -0 "$pid" 2>/dev/null || die "Flux controller exited early; see $LOG_DIR"
    done
    status="$(k -n "$namespace" get kustomization "$name" --ignore-not-found \
      -o jsonpath='{.status.lastAttemptedRevision}{" "}{.status.conditions[?(@.type=="Ready")].status}{" "}{.status.lastAppliedRevision}')" || return 1
    if [[ "$expected" == True && "$status" == "$rev True $rev" ]] ||
       [[ "$expected" == False && "$status" == "$rev False "* ]]; then
      log "$name at $rev Ready=$expected"
      return
    fi
    sleep 1
  done
  k -n "$namespace" get kustomization "$name" -o yaml >&2
  die "$name did not reach Ready=$expected at $rev (got $status)"
}

check_page() {
  local stage="$1" version="$2" client="check-$1" body
  if [[ "$stage" != broken ]]; then wait_canary_ready 60; fi
  local address=canary
  if [[ -n "${BIOHAZARD_VM:-}" ]]; then
    # The offline reference VM has no CoreDNS.
    address="$(k -n canary get service canary -o jsonpath='{.spec.clusterIP}')"
  fi
  CLIENT="$client" ADDRESS="$address" yq '.metadata.name = strenv(CLIENT) |
    .spec.containers[0].command[2] |= sub("http://canary/", "http://" + strenv(ADDRESS) + "/")' "$HARNESS_DIR/fixtures/routing-client.yaml" |
    k create --validate=false -f -
  wait_pod_phase canary "$client" Succeeded 45
  body="$(k -n canary logs "$client")"
  [[ "$body" == *"integration-canary-ok"* && "$body" == *"biohazard/$version"* ]] ||
    die "$stage returned the wrong page: $body"
  log "$stage served biohazard/$version"
}

publish() {
  git -C "$git_dir/work" push --quiet "$git_dir/repo.git" main
  rev="main@sha1:$(git -C "$git_dir/work" rev-parse HEAD)"
  k -n flux-system annotate gitrepository flux-system "reconcile.fluxcd.io/requestedAt=$rev" --overwrite
  wait_sync flux-system flux-system True
}

wait_sync flux-system flux-system True
wait_sync integration-system canary True
check_page install first

repo=(git -C "$git_dir/work" -c user.name=Integration -c user.email=integration@example.test)
yq -i '(select(.kind == "Secret") | .stringData.CANARY_VERSION) = "second"' "$root/canary.yaml"
"${repo[@]}" commit -qam 'Update only the namespace variable'
publish
wait_sync integration-system canary True
check_page update second
previous="$(k -n canary get endpoints canary -o jsonpath='{.subsets[*].addresses[*].targetRef.uid}')"
[[ -n "$previous" ]] || die "No ready endpoint after update"

yq -i '.spec.template.spec.containers[0].readinessProbe.httpGet.port = 8081' "$app/deployment.yaml"
"${repo[@]}" commit -qam 'Break canary readiness'
publish
wait_sync integration-system canary False
# Require the new Pod to be unready. A rolling Deployment may retain its old Pod.
failed="$(k -n canary get pods -l app=canary -o json | yq -er '
  .items[] | select(.spec.containers[0].readinessProbe.httpGet.port == 8081) |
  select(.status.conditions[] | select(.type == "Ready" and .status == "False")) |
  .metadata.uid')" || die "No unready Pod with the failed probe"
[[ -n "$failed" ]] || die "Missing UID for failed Pod"
backends="$(k -n canary get endpoints canary -o jsonpath='{.subsets[*].addresses[*].targetRef.uid}')"
available=false
if [[ -n "$backends" ]]; then
  [[ "$backends" == "$previous" && "$backends" != "$failed" ]] ||
    die "Unexpected ready endpoint during failed rollout: $backends"
  check_page broken second
  available=true
fi
# Count only kubelet warnings about this revision's probe, not Flux events.
warnings="$(k -n canary get events -o json | FAILED="$failed" yq -r '
  .items[] | select(.involvedObject.uid == strenv(FAILED) and .reason == "Unhealthy") |
  select(.message | contains("Readiness probe failed")) | .metadata.name')"
warning=false
if [[ -n "$warnings" ]]; then warning=true; fi
log "Previous Pod serving during failed rollout: $available, readiness warning: $warning"

"${repo[@]}" revert --no-edit HEAD
publish
wait_sync integration-system canary True
check_page recovery second
if [[ -n "${BIOHAZARD_VM:-}" ]]; then
  source "$HARNESS_DIR/policy-check.sh"
  check_policy
  printf 'RESULT {"availableDuringFailure":%s,"readinessWarning":%s}\n' "$available" "$warning"
else
  [[ "$available" == true && "$warning" == true ]] || die "Expected the previous backend and a readiness warning during the failed rollout"
fi
log "06-flux-reconcile passed"
