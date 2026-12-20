import json
import subprocess
import sys

out = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "runtimes", "--json"], text=True))
rs = [r for r in out.get("runtimes", []) if r.get("isAvailable") and r.get("platform") == "iOS"]
if not rs:
    print("No available iOS simulator runtime", file=sys.stderr)
    sys.exit(1)
rs.sort(key=lambda r: [int(x) for x in r.get("version", "0").split(".") if x.isdigit()])
runtime = rs[-1]
dts = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devicetypes", "--json"], text=True))["devicetypes"]
dt = next((d["identifier"] for d in dts if d["name"] == "iPhone 16"),
          next(d["identifier"] for d in dts if "iPhone" in d["name"]))
udid = subprocess.check_output(["xcrun", "simctl", "create", "sync-smoke", dt, runtime["identifier"]], text=True).strip()
print("runtime=" + runtime.get("name", runtime["identifier"]))
print("udid=" + udid)
