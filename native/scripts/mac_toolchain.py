"""Verify the Apple toolchain without registering devices or reading signing files."""
import json
import platform
import subprocess
from pathlib import Path


def check(lock):
    def read(*args):
        return subprocess.check_output(args, text=True).strip()

    mac = lock["macOS"]
    if platform.machine() != mac["architecture"]:
        raise SystemExit("Expected Apple silicon")
    if read("xcodebuild", "-version").splitlines() != [
            "Xcode " + mac["xcode"], "Build version " + mac["xcodeBuild"]]:
        raise SystemExit("Xcode differs from the Mac lock")
    for sdk in ("iphoneos", "iphonesimulator"):
        if read("xcrun", "--sdk", sdk, "--show-sdk-version") != mac["sdk"]:
            raise SystemExit(sdk + " SDK differs from the Mac lock")
    if ("Swift version " + mac["swift"] + " ") not in read("swift", "--version"):
        raise SystemExit("Swift differs from the Mac lock")
    return mac


if __name__ == "__main__":
    lock = json.loads((Path(__file__).resolve().parents[1] / "Configuration/toolchain-lock.json").read_text())
    mac = check(lock)
    print(f"PASS Apple silicon, Xcode {mac['xcodeBuild']}, Swift {mac['swift']}, iOS {mac['sdk']}")
