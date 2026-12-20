"""Invoke the same Biohazard test inside either disposable benchmark guest."""
import os
from pathlib import Path
from shutil import which
import subprocess
import sys

mode = sys.argv[1]
os.environ.update(K8S_IR_HAVE_FLUX="1", K8S_IR_WORK="/work", BIOHAZARD_VM=mode)
test = "/tests/integration/tests/06-flux-reconcile.sh"
cmd = ["bash", test]
if mode == "ir":
    cmd = ["python3", "/cluster.py", "/server", "/bin/kubectl", which("bash"),
           "/prepare.py", "/oci/images.json", "--", test]
result = subprocess.run(cmd)
if result.returncode:
    for log in Path("/work/logs").glob("*.log"):
        print(log.name, log.read_text()[-950:])
sys.exit(result.returncode)
