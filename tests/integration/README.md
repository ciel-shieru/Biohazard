# Integration tests (k8s-ir)

Integration tests against the k8s-ir mock Kubernetes API, per [ADR-0007](../../docs/adr/0007-integration-tests-with-k8s-ir.md). The same harness (`run.sh`) runs locally and in GitHub Actions; GHA `ubuntu-latest` is the **authoritative runtime verifier**. Offline render checks alone do not prove that manifests apply or that a workload reaches Ready.

## What k8s-ir is

[k8s-ir](https://github.com/whazor/k8s-ir) is a single-node mock Kubernetes API written in LLVM IR, built with Bazel 9.3.2 + Nix. Each run gets a fresh cluster and the API is ready in milliseconds. The server binds loopback only and the anonymous dev API allows any caller who can reach the port — **trusted development and test workloads only** (upstream warning).

## Upstream release

The harness builds [k8s-ir v0.2.0](https://github.com/whazor/k8s-ir/releases/tag/v0.2.0) from the pinned submodule. The default license is Apache-2.0. See the [upstream license notes](https://github.com/whazor/k8s-ir/blob/2af02961782799163252ca3af11028be8e63850c/README.md#license) for eBPF and fixture terms.

## Local runs need an amd64 Linux VM

k8s-ir needs Linux user namespaces, mount support, and bridge/veth. It **cannot run natively on macOS**. On Apple Silicon use an amd64 Linux VM (OrbStack or colima; the image catalog is amd64-only):

1. Create an amd64 Linux VM, e.g. `orb create --arch amd64 ubuntu test` or `colima start --arch amd64`.
2. Inside the VM install Nix and Bazel **outside mise** (mise has no Bazel/Nix backend; see the global AGENTS.md guidance): install Nix with the Determinate installer or `nix-installer`, then install Bazel 9.3.2 (bazelisk resolves the submodule's `.bazelversion`).
3. Configure `<nixpkgs>` for the build, e.g. `nix-channel --add https://channels.nixos.org/nixos-25.05 nixpkgs && nix-channel --update`.
4. Clone this repo in the VM, then run `mise install` (kubectl, kustomize, yq) and `task integration:build`, followed by `task integration:test`.

Local runs are best-effort. GHA is authoritative.

## Server privileges on GitHub runners

GitHub `ubuntu-latest` (Ubuntu 24.04) sets `kernel.apparmor_restrict_unprivileged_userns=1`, which blocks unprivileged user namespace creation for the non-root `runner` user. k8s-ir's connected network modes need exactly that capability (`network_start`: userns, then `unshare(CLONE_NEWNET)`, then bridge setup).

The Integration Tests workflow sets `kernel.apparmor_restrict_unprivileged_userns=0` on the ephemeral runner, then probes `unshare -Urn`. If that succeeds, k8s-ir runs as the unprivileged runner user. Fork runs 50522253205 and 50522806406 used this path with the original pin (`90e898c5`).

If the namespace probe fails and passwordless sudo is available, the harness falls back to running the server under sudo. Set `K8S_IR_SUDO=0` to require an unprivileged server or `K8S_IR_SUDO=1` to force sudo. The original pin returned HTTP 500 on Deployment creation with a root server and the catalog. Prefer the unprivileged path on GitHub runners.

Local Linux VMs where `unshare -Urn` works keep the ordinary non-sudo path, unchanged.

## Running in GitHub Actions

The [Integration Tests workflow](../../.github/workflows/integration.yaml) runs on PRs touching `kube/clusters/biohazard/flux/flux-repo.yaml`, `kube/clusters/integration/**`, `tests/integration/**`, `.taskfiles/integration/**`, `Taskfile.dist.yaml`, or the workflow itself, plus `workflow_dispatch`. It is fork-safe: zero secrets, `permissions: contents: read`, every action pinned by commit SHA, every downloaded binary checksum-verified. On failure it uploads server logs and kubectl state dumps (kubeconfig/token material is excluded).

## Tests

Run all: `task integration:test` or `tests/integration/run.sh`. Run one: `task integration:test T=03-canary-ready` or `tests/integration/run.sh 03-canary-ready`. Artifacts only: `task integration:build`. Interactive server shell: `task integration:shell`.

`NETWORK` (or `K8S_IR_NETWORK`) overrides the server mode for the workload tests (02, 03, 04, 06; default `rootless`). Test 05 always runs `ebpf` by design.

**Network mode and the image catalog:** k8s-ir needs a connected network mode (`rootless` or `ebpf`) for the offline image catalog. Upstream README: "This requires user namespaces, OverlayFS and one of the two connected network modes", and upstream's own launcher (submodule `build/cluster.py`) always pairs `K8S_IR_IMAGES` with `K8S_IR_NETWORK=rootless`. `isolated` works only WITHOUT a catalog — and without a catalog, containers with `command`/`args` are rejected (422 per `pkg/apiserver/dispatch.sql`), so the canary Deployment cannot apply. Every test therefore attaches the catalog and uses a connected mode.

**Policy admission** requires eBPF mode for both `cilium.io/v2` and `networking.k8s.io/v1` network policies. Test 01 checks that the profile renders both Cilium policies. Tests 02–05 remove exactly those two policies from the initial apply, and test 06 excludes them from its Git fixture. The [standard NetworkPolicy](fixtures/network-policy.yaml) lives outside the profile so each policy API can be tested independently.

- `01-profile-render` — `kustomize build kube/clusters/integration/flux` succeeds; yq assertions on expected kinds, namespaces and values (including the netpol pair). No cluster needed.
- `02-api-smoke` — fresh cluster in the workload network mode (rootless default); `/readyz`; node `local` exists; apply the profile (without `cilium.io/v2` documents) with `--validate=false`; namespaces and the vars ConfigMap exist. The catalog is attached because k8s-ir rejects container command/args with 422 without it; readiness assertions live in test 03.
- `03-canary-ready` — `rootless` mode with the catalog; apply without `cilium.io/v2`; the canary workload reaches readiness (Deployment `readyReplicas` == `spec.replicas` == 1 plus the Pod `Ready` condition — k8s-ir Deployments expose `Available`, not `Ready`, like upstream Kubernetes); `replicas=1`.
- `04-service-routing` — the Service ClusterIP routes to the canary through the in-process proxy (a client pod fetches the canary page); negative check: a non-matching selector has no endpoints. Apply without `cilium.io/v2`.
- `05-netpol-deny` tests the profile’s Cilium policies first, then the Kubernetes NetworkPolicy. Both ingress rules allow TCP port 8080 from clients labeled `app.kubernetes.io/part-of=integration` in the canary namespace. Set `K8S_IR_HAVE_EBPF_VM=1` and point `K8S_IR_CGROUP` to an empty cgroup v2 subtree on a dedicated privileged VM. The test skips if either setting is missing.
- `06-flux-reconcile` runs in CI. To run it locally on Linux, use `K8S_IR_HAVE_FLUX=1 tests/integration/run.sh 06-flux-reconcile`. The first run downloads the pinned Flux CLI and controllers.

### What the Flux test verifies

The test copies the integration profile to a disposable Git repository. It takes the substitution patch from Biohazard’s `0-biohazard-config` in `kube/clusters/biohazard/flux/flux-repo.yaml` and applies it to a child Kustomization in `integration-system`. A synthetic `biohazard-vars` Secret lives in that same namespace. The source is always local. The production GitRepository, credentials, Helm releases and infrastructure are outside this test.

1. Flux reconciles the root and child. A client Pod fetches `biohazard/first` through the canary Service.
2. A Git commit changes only the Secret. Flux substitutes the new value into the page and Pod template. A fresh client must receive `biohazard/second`.
3. A bad readiness port must fail the child health check for that commit. The failed Pod must be unready and have an `Unhealthy` Event for its readiness probe. The previous Pod must remain the only ready endpoint and serve `biohazard/second` to a new client.
4. A Git revert must restore readiness and serve `biohazard/second` again.

Note: test 06 serves the seeded repo over loopback HTTP using `git http-backend` (`git-http-server.py`), exactly as upstream `tests/cluster-template/gitops.py` does, because the flux CLI only accepts ssh/http/https source URLs (it rejects `git://` with "scheme not supported"). The helper binds `127.0.0.1` only, serves `/repo.git` only, and holds no credentials.

### Compare with K3s and Cilium

Run this manual test on Linux amd64 with access to KVM, Bazel, Nix and the pinned Mike Farah yq v4 binary on PATH. From the repository root, run both commands after changing fixtures or test code.

```bash
tests/integration/parity/prepare.sh
tests/integration/parity/run.sh
```

To compare a candidate k8s-ir build while keeping the reference stack and fixtures pinned, pass an absolute path to the compatible Linux server binary.

```bash
BIOHAZARD_SERVER=/path/to/k8s-ir/bazel-bin/k8s-ir tests/integration/parity/run.sh
```

Preparation builds the pinned submodule’s comparison disk and Cilium chart. It packages the same BusyBox image, Flux binaries, Biohazard patch and fixtures for both guests. The runner boots two disposable VMs sequentially with two CPUs and 4 GiB each. Both use snapshot disks and have no external network. The harness uses only guest kubeconfigs. Guest logs and JSON results are under `.local/k8s-ir-work/parity/results.*/`.

Each guest runs the Flux lifecycle above. The comparison checks whether the previous Pod UID still serves the updated page during failure and whether the failed Pod UID has an `Unhealthy` readiness probe Event. The report compares both guests first, then fails even if both guests agree that a required behavior is absent.

The original pin (`90e898c5`) dropped the previous backend and emitted no readiness warning. [The rollout fix](https://github.com/whazor/k8s-ir/commit/605c914149cd6a756889dd6e0bcd034b512c908f) in v0.2.0 should bring both results into line with K3s. Expect `availableDuringFailure` and `readinessWarning` to be `true` in both guests.

After recovery, both guests run the same ingress checks as test 05, once for each policy API. Before each installation a client without the required label must reach the Service. Labeled clients must succeed before and after the unlabeled client sees three consecutive transport denials. Removing the policies must restore access. A generic Pod failure cannot satisfy the denial check.

The offline K3s guest runs v1.34.1+k3s1 with Cilium 1.20.6 and kube-proxy replacement. It has no CoreDNS, so both guests use the Service ClusterIP. This exercises the canary ingress policy. It does not check DNS egress, the complete production policy set or multi-node routing.

## Version pins

- The k8s-ir submodule at `tests/integration/k8s-ir` tracks v0.2.0 at commit `2af02961782799163252ca3af11028be8e63850c`. Run `task integration:pin SHA=<sha>` to update the checkout, Taskfile, workflow and harness default together. The harness checks the checkout against the requested SHA before starting.
- Bazel: 9.3.2 (submodule `.bazelversion`; do not drift). bazelisk resolves it.
- Nix: the nixpkgs channel revision available on the runner/VM (`nixos-25.05` in the workflow); Renovate can track it later.
- kubectl: the harness uses whatever kubectl is on PATH — the repo's mise pin (1.35.4) locally, or kubectl v1.34.1 (sha256 `7721f265e18709862655affba5343e85e1980639395d5754473dafaadcaa69e3`, the upstream pin) in GHA. This skew vs upstream's tested client is documented; revisit in a follow-up ADR if it causes behavior differences.
- Flux CLI v2.10.2 (sha256 `bb8d4e122bbd22224ecbbd519e0ef65d74e2468410f4293ad56926d1db769544`) and the four controller binary layers (digests in `tests/integration/tests/06-flux-reconcile.sh`, matching the submodule `MODULE.bazel`) for the reconcile test.
- Canary images: referenced by exact k8s-ir catalog names (`registry.k8s.io/e2e-test-images/busybox:1.37.0-1`); upstream digest-pins them.

## Security posture

- Fresh cluster per test; the anonymous API is bound to loopback only; nothing listens outside the VM.
- No secrets anywhere: fixtures are plaintext, the kubeconfig holds no credentials, and failure artifacts exclude kubeconfig/token material.
- The workflow has zero secrets and read-only permissions, so it is safe for fork PRs.

## Deviations from the ADR recorded during implementation

1. Test 06 serves the seeded repo over loopback HTTP with `git http-backend` (the upstream pattern). An earlier iteration used loopback `git daemon` instead, but that was wrong: the flux CLI only accepts ssh/http/https source URLs and rejects `git://` outright, so the HTTP scheme is required for the CLI, not just for source-controller. Verified locally with flux v2.10.2: `create source git --export` accepts the http URL and rejects `git://`.
2. kubectl in GHA is the upstream-pinned v1.34.1 rather than the repo's mise 1.35.4, so the workflow needs no mise install step; local runs use mise 1.35.4. The skew is documented above.
3. Test 01's assertions use per-document `yq eval select` instead of `yq eval-all` array aggregation: in the pinned yq 4.55.1, `eval-all` evaluates per document rather than loading all documents into one array, so the array form was not viable; verified against the real binary.
4. Renovate guards the k8s-ir pin with a scoped `ignoreDeps` entry instead of ignoring `.gitmodules` wholesale, because `.gitmodules` also covers the pre-existing `dots/k9s/.source` submodule and ignoring it would change behavior for that dependency. The `git-submodules` manager is not enabled in this repo; the guard protects it if it ever is.
5. The workflow caches `/nix` as the ADR directs but restores the cache after `nix-installer-action` has run; first-run tuning of that ordering (and of `timeout-minutes`) is expected, as the ADR anticipates.
