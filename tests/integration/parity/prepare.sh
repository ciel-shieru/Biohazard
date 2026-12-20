#!/usr/bin/env bash
# Build the pinned offline VM and stage only the files needed by the canary test.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
source "$here/../lib.sh"
ensure_pin
need yq
export K8S_IR_HAVE_FLUX=1
bash "$HARNESS_DIR/tests/06-flux-reconcile.sh" --tools-only
cd "$SUBMODULE_DIR"
bazel build --jobs=2 //:server //tools/oci:prepare //tests/comparison/cilium:{disk,chart}
out="$WORK_DIR/parity"
payload="$(mktemp -d "$WORK_DIR/stage.XXXXXXXX")"
trap 'rm -rf "$payload"' EXIT
mkdir -p "$out" "$payload"/{bin,work,tests/integration/tests,kube/clusters/biohazard/flux}
cp -L "$(command -v yq)" "$payload/bin/yq"
cp -Lr "$WORK_DIR/flux-bin" "$payload/work/"
cp "$HARNESS_DIR"/{lib.sh,git-http-server.py,policy-check.sh} "$payload/tests/integration/"
cp -r "$HARNESS_DIR/fixtures" "$payload/tests/integration/"
cp "$HARNESS_DIR/tests/06-flux-reconcile.sh" "$payload/tests/integration/tests/"
cp -r "$PROFILE_DIR" "$payload/kube/clusters/"
cp "$REPO_ROOT/kube/clusters/biohazard/flux/flux-repo.yaml" "$payload/kube/clusters/biohazard/flux/"
cp tools/oci/prepare.py "$payload/"
base="$(bazel info output_base)"
external="$base/external"
source "$external/+network_vm+net_vm/vm.env"
image="$(yq '.spec.template.spec.containers[0].image' "$PROFILE_DIR/apps/canary/deployment.yaml")"
index="$external/+oci_catalog+e2e_images"
# Reuse the same platform manifest and layers in containerd and the IR catalog.
mkdir "$payload/oci"
IMAGE="$image" yq -e -o=json 'with_entries(select(.key == strenv(IMAGE))) | select(length == 1)' \
  "$index/images.json" >"$payload/oci/images.json"
for dir in blobs manifests; do ln -s "$index/$dir" "$payload/oci/$dir"; done
"$guest_python" tests/comparison/cilium/pack.py "$payload/canary.tar" "$payload/oci/images.json"
# The guest extracts this tar for K3s. The IR guest uses the original unpacker.
unlink "$payload/oci/manifests"
unlink "$payload/oci/blobs"
mkdir "$payload/oci/blobs"
while read -r blob; do cp "$index/$blob" "$payload/oci/$blob"; done < <(
  yq -r '.[] | (.config, .layers[])' "$payload/oci/images.json"
)
bash_path="$(grep -m1 -E '/[^/]{32}-bash-[0-9]' "$guest_paths")"
printf 'export PATH=%s/bin:%s/bin:$PATH\n' "$guest_git" "$bash_path" >"$payload/paths"
# Exclude the private staging directory itself so extraction preserves guest / permissions.
tar -cf "$out/payload.tar" -C "$payload" bin work tests kube prepare.py oci canary.tar paths
printf '%s\n' "$external" >"$out/external"
