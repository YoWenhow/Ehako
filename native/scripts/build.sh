#!/usr/bin/env bash
# Build the iPhone product without signing. Installation is a separate command.
set -euo pipefail
cd "$(dirname -- "${BASH_SOURCE[0]}")/.."
source scripts/env.sh
source scripts/xcode-build.sh
configuration=${1:-debug}
case "$configuration" in
    debug) variant=Debug ;;
    release) variant=Release ;;
    *) echo 'Usage: build.sh [debug|release]' >&2; exit 64 ;;
esac
bash scripts/doctor.sh
build_ehako_product "$variant" iOS

out="dist/$configuration"
mkdir -p "$out"
stage=$(mktemp -d "$out/package.XXXXXX")
trap 'rm -rf -- "$stage"' EXIT
mkdir "$stage/Payload"
ditto --norsrc "$app" "$stage/Payload/ErosNative.app"
ipa=ErosNative-unsigned.ipa
ditto -c -k --norsrc --keepParent "$stage/Payload" "$stage/$ipa"

verify_args=(--require-file-sharing --expected-icon-catalog Resources/AppIconCatalog/Assets.car)
if [[ "$variant" == Release ]]; then
    verify_args+=(--dsym "$app.dSYM")
fi
python3 -B scripts/verify-ipa.py "$stage/$ipa" "${verify_args[@]}" > "$stage/verification.json"
mv "$stage/$ipa" "$stage/verification.json" "$out/"
if [[ "$variant" == Release ]]; then
    ditto "$app.dSYM" "$out/ErosNative.app.dSYM"
fi
shasum -a 256 "$out/$ipa" > "$out/SHA256SUMS"
cat "$out/verification.json"

manifest_args=("$configuration")
if [[ -n "${2:-}" ]]; then manifest_args+=(--snapshot-manifest "$2"); fi
python3 -B scripts/write-build-manifest.py "${manifest_args[@]}"
python3 -B scripts/audit-distribution.py "$out/$ipa" \
    --build-manifest "$out/build-manifest.json" > "$out/distribution.json"
