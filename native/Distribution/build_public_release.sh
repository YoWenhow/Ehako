#!/usr/bin/env bash
# Build with the same shared Xcode scheme as a local unsigned Release.
set -euo pipefail
export PYTHONDONTWRITEBYTECODE=1
mkdir -p "$1"
out=$(cd "$1" && pwd)
cd "$(dirname "$0")/.."

if [[ ${GITHUB_EVENT_NAME:-} == push ]]; then
    git merge-base --is-ancestor HEAD refs/remotes/origin/main
fi
if [[ ${GITHUB_ACTIONS:-} == true ]]; then
    xcode=$(python3 -c 'import json; print(json.load(open("Configuration/toolchain-lock.json"))["macOS"]["xcode"])')
    export DEVELOPER_DIR="/Applications/Xcode_${xcode}.app/Contents/Developer"
fi
python3 -B Distribution/prepare_release.py "$out" --check-version
python3 -B scripts/test-release-gates.py
bash scripts/build.sh release
python3 -B Distribution/prepare_release.py "$out" --ipa dist/release/ErosNative-unsigned.ipa
