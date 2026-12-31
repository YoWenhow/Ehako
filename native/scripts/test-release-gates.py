#!/usr/bin/env python3
"""Exercise the release manifest and resource checker without an SDK or device."""
import hashlib
import json
import plistlib
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
import zipfile
from pathlib import Path

from build_input_files import PROJECT_LOCK, SCHEMES, digest, source_files, validate_snapshot

root = Path(__file__).resolve().parents[1]
sources = source_files(root)
assert any(r["path"].startswith("Prototypes/F21ArchiveExtraction/Sources/") for r in sources)
assert any(r["path"].startswith("Vendor/ZIPFoundation/Sources/") for r in sources)
for prefix in ("Prototypes/F21ArchiveExtraction/", "Ehako.xcodeproj/project.pbxproj", PROJECT_LOCK,
               f"{SCHEMES}/Ehako.xcscheme", f"{SCHEMES}/EhakoPackages.xcscheme"):
    try:
        validate_snapshot(root, [row for row in sources if not row["path"].startswith(prefix)])
    except ValueError as exc:
        assert "Incomplete snapshot" in str(exc)
    else:
        raise AssertionError("Snapshot missing " + prefix + " was accepted")

# A package product can build while its automatic scheme has no test action.
tests = ET.parse(root / SCHEMES / "EhakoPackages.xcscheme").findall(
    "./TestAction/Testables/TestableReference[@skipped='NO']/BuildableReference")
packages = [p.parent for p in (root / "Packages").glob("*/Package.swift")]
packages.append(root / "Prototypes/F21ArchiveExtraction")
expected_tests = [(p.relative_to(root).as_posix(), p.name + "Tests") for p in packages]
assert sorted((t.get("ReferencedContainer").removeprefix("container:"), t.get("BlueprintIdentifier"))
              for t in tests) == sorted(expected_tests), "EhakoPackages test membership differs from local packages"

if sys.platform == "darwin":
    # Plain PBX groups have explicit membership. Catch missing or duplicated App sources.
    objects = json.loads(subprocess.check_output([
        "plutil", "-convert", "json", "-o", "-", root/"Ehako.xcodeproj/project.pbxproj"
    ]))["objects"]
    references = {v.get("path") for v in objects.values() if v["isa"] == "PBXFileReference"}
    assert all(path in references for path, _ in expected_tests), "Missing local package file reference"
    target, = [v for v in objects.values() if v.get("productType") == "com.apple.product-type.application"]
    phase, = [objects[i] for i in target["buildPhases"] if objects[i]["isa"] == "PBXSourcesBuildPhase"]
    compiled = [objects[objects[i]["fileRef"]]["path"] for i in phase["files"]]
    prefix = "Sources/ErosNative/"
    expected = [row["path"][len(prefix):] for row in sources
                if row["path"].startswith(prefix) and row["path"].endswith(".swift")]
    assert sorted(compiled) == sorted(expected), "Ehako target source membership differs from Sources"

def fixture_ipa(path, build, executable=b"synthetic executable", extra=False):
    prefix = "Payload/ErosNative.app/"
    with zipfile.ZipFile(path, "w") as ipa:
        ipa.writestr(prefix + "ErosNative", executable)
        ipa.writestr(prefix + "Info.plist", plistlib.dumps({"CFBundleVersion": build, "CFBundleShortVersionString": "0.0"}))
        for name, source in {
            "AppIcon.png": "Resources/AppIcon.png",
            "ThirdPartyNotices.txt": "Sources/ErosNative/Resources/ThirdPartyNotices.txt",
            "ZIPFoundation_ZIPFoundation.bundle/PrivacyInfo.xcprivacy": "Vendor/ZIPFoundation/Sources/ZIPFoundation/Resources/PrivacyInfo.xcprivacy",
        }.items():
            ipa.write(root/source, prefix + name)
        if extra:
            ipa.writestr(prefix + "unexpected-fixture.txt", b"unlisted")

with tempfile.TemporaryDirectory(prefix="eros-distribution-") as tmp:
    folder = Path(tmp)
    source = folder/"original.ipa"
    candidate = folder/"candidate.ipa"
    manifest = folder/"manifest.json"
    fixture_ipa(source, "1")
    list_hash = hashlib.sha256(json.dumps(sources, sort_keys=True).encode()).hexdigest()
    manifest.write_text(json.dumps({"build": "1", "artifact": {"sha256": digest(source), "status": "PASS"},
        "sourceFiles": sources, "sourceManifestSHA256": list_hash, "sourceFilesSHA256": list_hash}))
    cmd = [sys.executable, str(root/"scripts/audit-distribution.py"), str(candidate),
           "--build-manifest", str(manifest), "--source-ipa", str(source)]
    fixture_ipa(candidate, "2")
    result = json.loads(subprocess.check_output(cmd))
    assert result["build"] == "2" and result["provenance"]["sourceBuild"] == "1"
    for name, options, reason in (
        ("changed executable", {"executable": b"different"}, "changed bundled payload"),
        ("unlisted resource", {"extra": True}, "Unexpected packaged file"),
    ):
        fixture_ipa(candidate, "2", **options)
        res = subprocess.run(cmd, capture_output=True, text=True)
        assert res.returncode != 0 and reason in res.stderr, name
print("PASS: complete native inputs, build-number-only variant, changed payload and unexpected resource")

# A different signing prefix or suffix would install another empty container.
with tempfile.TemporaryDirectory(prefix="ehako-identity-") as tmp:
    ipa = Path(tmp) / "fixture.ipa"
    expected = "org.ehako.app"
    for bundle in ("XTL-TEST." + expected, expected + ".test", "com.example.ehako"):
        with zipfile.ZipFile(ipa, "w") as archive:
            archive.writestr("Payload/ErosNative.app/Info.plist", plistlib.dumps({"CFBundleIdentifier": bundle}))
        verify = [sys.executable, str(root / "scripts/verify-ipa.py"), str(ipa)]
        for override, reason in [([], "unexpected bundle ID"), (["--expected-bundle-id", bundle], "exact native Ehako")]:
            result = subprocess.run(verify + override, text=True, capture_output=True)
            assert result.returncode and reason in result.stderr, (bundle, result.stderr)
print("PASS: prefixed, suffixed and development IDs rejected, including explicit overrides")
