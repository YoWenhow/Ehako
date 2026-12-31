#!/usr/bin/env bash
# Source from a build entry point after setting the native working directory.
# Query the same scheme used by Run. All generated files stay outside the snapshot inputs.
build_ehako_product() {
    local configuration=$1 platform=$2
    local -a options=(-project Ehako.xcodeproj -scheme Ehako -configuration "$configuration"
        -destination "generic/platform=$platform" -derivedDataPath "$PWD/dist/DerivedData"
        -onlyUsePackageVersionsFromResolvedFile -jobs "${EROS_BUILD_JOBS:-4}")
    if [[ "$platform" == iOS ]]; then
        options+=(CODE_SIGNING_ALLOWED=NO)
    else
        options+=(ARCHS=arm64)
    fi
    xcodebuild "${options[@]}" build
    products=$(xcodebuild "${options[@]}" -showBuildSettings -json | python3 -c '
import json,sys
settings, = [item["buildSettings"] for item in json.load(sys.stdin) if item["target"] == "Ehako"]
print(settings["TARGET_BUILD_DIR"])')
    app="$products/ErosNative.app"
    test -x "$app/ErosNative"
}
