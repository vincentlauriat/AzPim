#!/bin/bash
# Runs the core's SchemaMigrationTests (both store fixtures) on an iOS simulator of the given major version, then
# fails unless both tests reported a pass in the log (a filter that matches nothing "succeeds" with zero tests).
# Usage: Scripts/ci-sim-migration-tests.sh <iOS major, e.g. 17> [derived data path]
set -euo pipefail

major="$1"
derived="${2:-build/DD-migration-ios$major}"
root="$(cd "$(dirname "$0")/.." && pwd)"
case "$derived" in /*) ;; *) derived="$root/$derived" ;; esac

xcrun simctl list runtimes
# Newest available runtime of that major, and an iPhone it supports.
read -r runtime device_type < <(xcrun simctl list runtimes -j | python3 -c '
import json, sys
major = sys.argv[1]
runtimes = [r for r in json.load(sys.stdin)["runtimes"]
            if r["platform"] == "iOS" and r.get("isAvailable") and r["version"].split(".")[0] == major]
if not runtimes:
    sys.exit(f"no available iOS {major} runtime")
best = max(runtimes, key=lambda r: [int(p) for p in r["version"].split(".")])
phones = [d for d in best.get("supportedDeviceTypes", []) if d.get("productFamily") == "iPhone"]
if not phones:
    sys.exit(f"no iPhone for iOS {best['version']}")
print(best["identifier"], phones[0]["identifier"])
' "$major")
echo "Runtime: $runtime, device: $device_type"
udid="$(xcrun simctl create "AzPim migration iOS $major" "$device_type" "$runtime")"
trap 'xcrun simctl delete "$udid" || true' EXIT

log="$(mktemp)"
cd "$root/Packages/AzPimCore"
xcodebuild -scheme AzPimCore -destination "id=$udid" -derivedDataPath "$derived" \
    -only-testing:AzPimCoreTests/SchemaMigrationTests CODE_SIGNING_ALLOWED=NO test 2>&1 | tee "$log"

for test in frozenV1MatchesTheReleasedStore releasedStoreOpensWithEverythingKept; do
    grep -E "Test $test\(.*passed" "$log" || { echo "::error::$test did not pass on iOS $major"; exit 1; }
done
