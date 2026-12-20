#!/usr/bin/env bash
# Reuse the pinned benchmark's offline disk, initramfs and snapshot-only QEMU launch.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
source "$here/../lib.sh"
out="$WORK_DIR/parity"
[[ -s "$out/external" ]] || die "Run parity/prepare.sh first"
external="$(cat "$out/external")"
busybox="$(awk -F'"' '/^BUSYBOX = / {print $2}' "$external/+nix_tools+tools/paths.bzl")"
bench=tests/comparison/cilium
assets="$SUBMODULE_DIR/bazel-bin/$bench"
TEST_TMPDIR="$(mktemp -d "$out/run.XXXXXXXX")"
export TEST_TMPDIR
trap 'rm -rf "$TEST_TMPDIR"' EXIT
export BENCH_ORDER="ir cilium"
TEST_UNDECLARED_OUTPUTS_DIR="$(mktemp -d "$out/results.XXXXXXXX")"
export TEST_UNDECLARED_OUTPUTS_DIR
log "Guest logs and comparison results: $TEST_UNDECLARED_OUTPUTS_DIR"
cd "$TEST_TMPDIR"
mkdir -p build "$bench"
cp "$SUBMODULE_DIR/build/cluster.py" build/
cp "$here"/{run.py,report.py} "$bench/"
# Supply our offline workload in the probe slot. Import the canary before K3s boots.
sed -e '/kubectl get nodes/a        kubectl -n kube-system logs ds/cilium -c mount-cgroup' -e '/^if grep -qw bench=cilium/i\
tar xf /probe -C / || poweroff -f\
rm /probe\
. /paths\
mv /canary.tar /var/lib/rancher/k3s/agent/images/' \
  "$SUBMODULE_DIR/$bench/guest.sh" >"$bench/guest.sh"
bash "$SUBMODULE_DIR/$bench/vm.sh" "$external/+network_vm+net_vm/vm.env" \
  "$assets/base.ext4" "$assets/install.yaml" "$out/payload.tar" \
  "${BIOHAZARD_SERVER:-$SUBMODULE_DIR/bazel-bin/k8s-ir}" "$busybox/bin/busybox"
