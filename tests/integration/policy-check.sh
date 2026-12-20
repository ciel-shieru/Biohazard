#!/usr/bin/env bash
# Source after lib.sh with a healthy canary and no policies managed by Flux.

policy_probe() {
  local client="$1" stage="$2" expected="$3" ip="$4"
  local name="canary-client-$client-$stage" probe output
  log "Checking $name against $ip ($expected)"
  # Require three consecutive transport denials after policy convergence.
  probe=$(cat <<'PROBE'
ip=$1
expected=$2
denials=0
for attempt in 1 2 3 4 5 6 7 8 9 10; do
  if response=$(wget -T 3 -O - "http://$ip/" 2>&1); then
    case "$response" in
      *integration-canary-ok*) result=allowed ;;
      *) echo "Unexpected HTTP response: $response"; exit 1 ;;
    esac
    denials=0
  else
    echo "$response"
    case "$response" in
      *"Operation not permitted"*|*"Permission denied"*|*"timed out"*)
        denials=$((denials + 1))
        result=denied ;;
      *) denials=0; result=unknown ;;
    esac
  fi
  if [ "$result" = "$expected" ] && { [ "$result" = allowed ] || [ "$denials" -ge 3 ]; }; then
    echo "policy-result=$result"
    exit 0
  fi
  sleep 1
done
echo "Expected $expected, last result $result"
exit 1
PROBE
)
  CLIENT="$client" NAME="$name" PROBE="$probe" IP="$ip" EXPECTED="$expected" yq '
    select(.metadata.name == ("canary-client-" + strenv(CLIENT))) |
    .metadata.name = strenv(NAME) |
    .spec.containers[0].command = ["sh", "-c", strenv(PROBE), "probe", strenv(IP), strenv(EXPECTED)]
  ' "$HARNESS_DIR/fixtures/netpol-clients.yaml" | k create --validate=false -f -
  wait_pod_phase canary "$name" Succeeded 90
  output="$(k -n canary logs "$name")"
  [[ "$output" == *"policy-result=$expected"* ]] || die "$name missing probe result: $output"
}

check_ingress() {
  local kind="$1" policy="$2" ip
  ip="$(k -n canary get service canary -o jsonpath='{.spec.clusterIP}')"
  [[ "$ip" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || die "Expected IPv4 canary ClusterIP, got '$ip'"
  policy_probe deny "$kind-baseline" allowed "$ip"
  k apply --validate=false -f "$policy"
  policy_probe allow "$kind-enforced" allowed "$ip"
  policy_probe deny "$kind-enforced" denied "$ip"
  policy_probe allow "$kind-control" allowed "$ip"
  k delete --wait=false -f "$policy"
  policy_probe deny "$kind-restored" allowed "$ip"
  log "$kind ingress policy check passed"
}

check_policy() {
  check_ingress cilium "$PROFILE_DIR/apps/canary/netpol.yaml"
  check_ingress kubernetes "$HARNESS_DIR/fixtures/network-policy.yaml"
}
