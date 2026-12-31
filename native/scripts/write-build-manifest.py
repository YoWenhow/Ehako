#!/usr/bin/env python3
"""Numeric/hash-only build provenance; never enumerate credentials or device IDs."""
import argparse, hashlib, json, plistlib, subprocess
from build_input_files import PROJECT_LOCK, source_files, validate_snapshot
from pathlib import Path
p=argparse.ArgumentParser();p.add_argument('configuration',choices=['debug','release']);p.add_argument('--snapshot-manifest',type=Path);a=p.parse_args()
root=Path(__file__).resolve().parents[1]
def digest(path): return hashlib.sha256(path.read_bytes()).hexdigest()
def run(*cmd): return subprocess.check_output(cmd,cwd=root,text=True,stderr=subprocess.STDOUT).strip()
lock=json.loads((root/'Configuration/toolchain-lock.json').read_text())
from mac_toolchain import check
version = run("swift", "--version")
mac = check(lock)
registered = ["iphoneos " + mac["sdk"], "iphonesimulator " + mac["sdk"]]
darwin = {"version": mac["sdk"], "xcodeBuild": mac["xcodeBuild"]}
resolved=[root/PROJECT_LOCK,*sorted((root/'Packages').glob('*/Package.resolved'))]
pins=[]
for f in resolved:
    value=json.loads(f.read_text());pins.append({'path':str(f.relative_to(root)),'sha256':digest(f),'pins':value['pins']})
if any(item['pins']!=pins[0]['pins'] for item in pins): raise SystemExit('Dependency locks disagree')
if a.snapshot_manifest:
    source=json.loads(a.snapshot_manifest.read_text())
    validate_snapshot(root, source)
    source_digest=digest(a.snapshot_manifest)
else:
    source=source_files(root)
    source_digest=hashlib.sha256(json.dumps(source,sort_keys=True).encode()).hexdigest()
info=plistlib.loads((root/'Configuration/Info.plist').read_bytes())
artifact=json.loads((root/f'dist/{a.configuration}/verification.json').read_text())
if artifact['status']!='PASS' or artifact['build']!=info['CFBundleVersion']:raise SystemExit('Artifact verification mismatch')
report={'schemaVersion':2,'configuration':a.configuration,'build':info['CFBundleVersion'],'bundleID':artifact['bundleID'],'swift':version,'xcode':mac['xcode'],'toolchainLockSHA256':digest(root/'Configuration/toolchain-lock.json'),'registeredSDKs':registered,'lockedDarwinSDK':darwin,'dependencies':pins,'sourceManifestSHA256':source_digest,'sourceFilesSHA256':hashlib.sha256(json.dumps(source,sort_keys=True).encode()).hexdigest(),'sourceFileCount':len(source),'sourceFiles':source,'artifact':artifact,'signing':'NOT_RUN','reproducibilityMeaning':'clean source/build directory; SDK and installed toolchain reused; byte-identical IPA not asserted'}
out=root/f'dist/{a.configuration}/build-manifest.json';out.write_text(json.dumps(report,indent=2)+'\n');print('Build manifest verified: '+str(out.relative_to(root)))
