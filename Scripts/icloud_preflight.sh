#!/bin/bash
# Real iCloud acceptance preflight for one signed app, with optional peer evidence.
#
# This script does NOT accept any Apple agreement and does not create signing
# assets. It only reports whether this Mac can actually upload to iCloud and
# whether the requested peer evidence exists. A BLOCKED result must never be
# turned into a PASS report.
#
# Usage:
#   Scripts/icloud_preflight.sh
#   Scripts/icloud_preflight.sh --app /path/to/signed/CodeTime.app
#   Scripts/icloud_preflight.sh --peer-evidence /path/to/macB-evidence.json
#
# Exit codes: 0 = READY, 3 = BLOCKED, 2 = usage/environment error.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

PEER=""
EXPLICIT_APP=""
while [ $# -gt 0 ]; do
  case "$1" in
    --peer-evidence) PEER="${2:?--peer-evidence requires a path}"; shift 2 ;;
    --app) EXPLICIT_APP="${2:?--app requires a path}"; shift 2 ;;
    -h|--help) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

echo "ICLOUD_PRECHECK_BEGIN $(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "host_fingerprint=$(hostname | shasum -a 256 | cut -d' ' -f1)"
echo "model=$(sysctl -n hw.model 2>/dev/null || echo unknown)"
echo "macos=$(sw_vers -productVersion 2>/dev/null || echo unknown)"

BLOCKED=0
note() { echo "$1"; }
block() { echo "BLOCKED: $1"; BLOCKED=1; }

# 1. Signing identities. Presence is necessary, not sufficient: iCloud also
# needs a provisioning profile with the iCloud feature.
if [ -z "$EXPLICIT_APP" ]; then
  IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  if echo "$IDENTITIES" | grep -q 'Apple Development\|Apple Distribution\|Developer ID Application'; then
    echo "signing_identity=present"
  else
    block "no Apple code signing identity"
  fi

# 2. App Store Connect access. The ASC API reports PLA state precisely; ignore
# failures when the tool is not installed, but do not treat "unknown" as ready.
  if command -v asc >/dev/null 2>&1; then
    ASC_OUT="$(asc bundle-ids list 2>&1 || true)"
    if echo "$ASC_OUT" | grep -q 'PLA\|Program License Agreement'; then
      block "Apple Developer Program License Agreement not accepted"
    elif echo "$ASC_OUT" | grep -qi 'bundle\|identifier'; then
      echo "asc_api=ready"
    else
      note "asc_api=not-confirmed"
    fi
  else
    note "asc_api=unknown (asc not installed)"
  fi
fi

# 3. Real iCloud upload. Prefer the signed app: an unsigned CLI probe cannot
# exercise the embedded iCloud entitlement and would under-report capability.
APP="${EXPLICIT_APP:-$ROOT/.build/DerivedData/Build/Products/BetaICloud/CodeTime.app}"
APP_BIN="$APP/Contents/MacOS/CodeTime"
matches_icloud_profile() {
  python3 - "$APP" "$PROFILE" <<'PY'
import datetime
import fnmatch
import json
import pathlib
import plistlib
import subprocess
import sys

app, profile_path = sys.argv[1:]
try:
    signed = plistlib.loads(subprocess.check_output(
        ["codesign", "-d", "--entitlements", ":-", app], stderr=subprocess.DEVNULL))
    profile = plistlib.loads(subprocess.check_output(["security", "cms", "-D", "-i", profile_path]))
    with (pathlib.Path(app) / "Contents/Info.plist").open("rb") as info_file:
        info = plistlib.load(info_file)
    bundle_id = info["CFBundleIdentifier"]
    allowed = profile["Entitlements"]
    app_id_key = "com.apple.application-identifier"
    app_id = signed.get(app_id_key) or signed.get("application-identifier", "")
    pattern = allowed.get(app_id_key) or allowed.get("application-identifier", "")
    container_key = "com.apple.developer.icloud-container-identifiers"
    signed_containers = signed.get(container_key, [])
    allowed_containers = allowed.get(container_key, [])
    signed_team = signed.get("com.apple.developer.team-identifier")
    services_key = "com.apple.developer.icloud-services"
    profile_services = allowed.get(services_key, [])
    expiry = profile["ExpirationDate"].replace(tzinfo=datetime.timezone.utc)
    valid = (bool(signed_team) and signed_team in profile["TeamIdentifier"]
             and app_id.endswith("." + bundle_id) and fnmatch.fnmatchcase(app_id, pattern)
             and expiry > datetime.datetime.now(datetime.timezone.utc)
             and "iCloud.com.codetime.app" in signed_containers
             and set(signed_containers) <= set(allowed_containers)
             and "CloudDocuments" in signed.get(services_key, [])
             and ("CloudDocuments" in profile_services or "*" in profile_services))
    if valid:
        def redact(value):
            if isinstance(value, str):
                return "<redacted>" if value.startswith(("/", "file:")) or "@" in value else value
            if isinstance(value, list):
                return [redact(item) for item in value]
            if isinstance(value, dict):
                return {key: redact(item) for key, item in value.items()}
            return value

        print("ICLOUD_SIGNED_IDENTITY " + json.dumps({
            "gitCommit": info.get("CodeTimeSourceCommit") or None,
            "bundleIdentifier": bundle_id, "applicationIdentifier": app_id,
            "teamIdentifier": signed_team, "profileUUID": profile["UUID"],
            "containerIdentifiers": signed_containers, "entitlements": redact(signed),
        }, sort_keys=True, default=lambda _: "<redacted>"))
except (OSError, ValueError, KeyError, TypeError, subprocess.CalledProcessError):
    valid = False
sys.exit(not valid)
PY
}
PROFILE="$APP/Contents/embedded.provisionprofile"
if [ -x "$APP_BIN" ] && [ -f "$PROFILE" ] && codesign --verify --deep --strict "$APP" && \
  matches_icloud_profile; then
  echo "signed_app=valid,icloud_entitlements=present,profile_app_id_team_container=valid"
  set +e
  SELFTEST_OUT="$("$APP_BIN" --icloud-selftest 2>&1)"
  SELFTEST_STATUS=$?
  set -e
  echo "$SELFTEST_OUT"
  if [ "$SELFTEST_STATUS" -ne 0 ] || ! grep -q '^ICLOUD_SELFTEST_READY .*uploaded=true$' <<<"$SELFTEST_OUT"; then
    block "signed app iCloud self-test failed (exit $SELFTEST_STATUS)"
  fi
elif [ -n "$EXPLICIT_APP" ]; then
  block "candidate app is missing, fails signature verification, or lacks required iCloud entitlements/profile"
else
  block "signed app missing or invalid (unsigned iCloud Drive probe is diagnostic only)"
  CLOUD_DOCS="$HOME/Library/Mobile Documents/com~apple~CloudDocs"
  if [ ! -d "$CLOUD_DOCS" ]; then
    block "iCloud Drive directory not found: $CLOUD_DOCS"
  else
    PROBE="$(mktemp /tmp/codetime-icloud-probe-XXXXXX.swift)"
    trap 'rm -f "$PROBE"' EXIT
    cat >"$PROBE" <<'SWIFT'
import Foundation
let folder = NSHomeDirectory() + "/Library/Mobile Documents/com~apple~CloudDocs"
let url = URL(fileURLWithPath: folder).appendingPathComponent("codetime-preflight-\(UUID().uuidString).txt")
do {
    try Data("preflight".utf8).write(to: url)
} catch {
    print("probe_write_error=\(error)")
    exit(4)
}
defer { try? FileManager.default.removeItem(at: url) }
let keys: Set<URLResourceKey> = [
    .isUbiquitousItemKey, .ubiquitousItemIsUploadedKey,
    .ubiquitousItemUploadingErrorKey,
]
var lastError: Error?
for attempt in 0..<30 {
    do {
        let values = try url.resourceValues(forKeys: keys)
        if let error = values.ubiquitousItemUploadingError {
            lastError = error
            print("upload_retry=\(attempt + 1) error=\(error.localizedDescription)")
            print("upload_retry_domain=\((error as NSError).domain)")
            print("upload_retry_code=\((error as NSError).code)")
        } else if values.isUbiquitousItem == true, values.ubiquitousItemIsUploaded == true {
            print("ubiquitous=true")
            print("uploaded=true")
            exit(0)
        }
    } catch {
        lastError = error
        print("metadata_error=\(error.localizedDescription)")
    }
    Thread.sleep(forTimeInterval: 1)
}
print("upload_timeout=true")
if let lastError { print("last_error=\(lastError.localizedDescription)") }
exit(3)
SWIFT
    set +e
    PROBE_OUT="$(swift "$PROBE" 2>&1)"
    PROBE_STATUS=$?
    set -e
    echo "$PROBE_OUT"
    if [ "$PROBE_STATUS" -ne 0 ]; then
      block "iCloud Drive upload was not confirmed (exit $PROBE_STATUS)"
    fi
  fi
fi

# 4. The second Mac's evidence must exist and be from a different host. This is
# the only accepted proof that a real second Mac participated.
if [ -n "$PEER" ]; then
  if [ ! -f "$PEER" ]; then
    PEER_BLOCKED=1
    block "missing second-Mac evidence: $PEER"
  else
    if ! python3 - "$PEER" "$(hostname)" <<'PY'
import json, sys
path, host = sys.argv[1], sys.argv[2]
try:
    data = json.load(open(path))
except Exception as error:
    print(f"BLOCKED: second-Mac evidence is not valid JSON: {error}")
    sys.exit(1)
peer = data.get("host")
if not peer or peer == host:
    print(f"BLOCKED: evidence host={peer!r} equals current host={host!r}; not a second Mac")
    sys.exit(1)
if data.get("verified") is not True:
    print("BLOCKED: second-Mac restore verification did not pass (verified != true)")
    sys.exit(1)
print(f"peer_host={peer}")
print("peer_verified=true")
PY
    then
      PEER_BLOCKED=1
      BLOCKED=1
    fi
  fi
else
  note "peer_evidence=not-provided"
fi

if [ "$BLOCKED" -ne 0 ]; then
  if [ "${PEER_BLOCKED:-0}" -ne 0 ]; then
    echo "DUAL_MAC_ACCEPTANCE_BLOCKED"
  else
    echo "LOCAL_ICLOUD_PREFLIGHT_BLOCKED"
    echo "ICLOUD_PRECHECK_BLOCKED"
  fi
  exit 3
fi
if [ -n "$PEER" ]; then
  echo "DUAL_MAC_ACCEPTANCE_READY"
else
  echo "LOCAL_ICLOUD_PREFLIGHT_READY"
  echo "（本机预检通过不等于双 Mac 验收通过；需要 --peer-evidence）"
fi
