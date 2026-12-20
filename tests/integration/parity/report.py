"""Compare results only after both disposable guests completed their assertions."""
import json
from pathlib import Path
import sys

fields = {
    "availableDuringFailure": "Previous Pod still serves HTTP",
    "readinessWarning": "Failed Pod has a readiness warning",
}
results = {Path(p).stem: json.loads(Path(p).read_text()) for p in sys.argv[1:]}
if set(results) != {"ir", "cilium"}:
    sys.exit("Expected results from both k8s-ir and K3s/Cilium")
for mode, result in results.items():
    if result.keys() != fields.keys() or not all(isinstance(v, bool) for v in result.values()):
        sys.exit(f"Invalid {mode} results: {result}")
for key, label in fields.items():
    print(f"{label}: k8s-ir={results['ir'][key]} K3s/Cilium={results['cilium'][key]}")
if results["ir"] != results["cilium"]:
    sys.exit("Biohazard behavior differs between k8s-ir and K3s/Cilium")
if not all(results["ir"].values()):
    sys.exit("Both guests must retain the previous backend and emit a readiness warning")
