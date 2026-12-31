#!/usr/bin/env bash
# Check only the build toolchain. No signing or device access.
set -euo pipefail
script_dir=$(cd "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$script_dir/env.sh"
if [[ $(uname -s) == Darwin ]]; then
    exec python3 -B "$script_dir/mac_toolchain.py"
fi
python3 - "$script_dir/../Configuration/toolchain-lock.json" <<'PY'
import json, subprocess, sys
from pathlib import Path
swift = json.loads(Path(sys.argv[1]).read_text())["swift"]
if "Swift version " + swift["selectedVersion"] + " " not in subprocess.check_output(["swift", "--version"], text=True):
    raise SystemExit("Linux Swift differs from lock")
print("PASS Linux Swift package toolchain. Building the iOS app requires Xcode on macOS.")
PY
