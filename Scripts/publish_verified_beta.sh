#!/bin/bash
set -euo pipefail

TAG="${1:?expected Beta tag}"
RUN="${2:?expected candidate run ID}"
if [[ ! "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+-beta\.[0-9]+$ || ! "$RUN" =~ ^[0-9]+$ ]]; then
  echo "Invalid Beta tag or candidate run ID" >&2
  exit 2
fi
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
./Scripts/validate_release_tag.sh "$TAG" "${GITHUB_SHA:?expected candidate commit}"

ATTEMPT="$(gh api "repos/$GITHUB_REPOSITORY/actions/runs/$RUN" | jq -er --arg sha "$GITHUB_SHA" \
  'select(.head_sha == $sha and .conclusion == "success" and .name == "Release CodeTime") | .run_attempt')"
if [[ ! "$ATTEMPT" =~ ^[0-9]+$ ]]; then
  echo "Candidate execution attempt could not be verified" >&2
  exit 1
fi

WORK="$(mktemp -d "${RUNNER_TEMP:-/tmp}/codetime-verified-beta.XXXXXX")"
MOUNT="$WORK/mount"
MOUNTED=0
cleanup() {
  if [[ "$MOUNTED" == 1 ]]; then hdiutil detach "$MOUNT" -quiet || return; fi
  rm -rf "$WORK"
}
trap cleanup EXIT
for FILES in 100000 1000000; do
  PERF="$WORK/performance-$FILES"
  gh run download "$RUN" --repo "$GITHUB_REPOSITORY" --name "codetime-v3-performance-$FILES-$RUN-$ATTEMPT" --dir "$PERF"
  DIGEST="$(shasum -a 256 "$PERF/v3-performance.log" | awk '{print $1}')"
  jq -e --arg sha "$GITHUB_SHA" --arg run "$RUN" --arg attempt "$ATTEMPT" --arg digest "$DIGEST" \
    '.commit == $sha and .run_id == $run and .run_attempt == $attempt and .configuration == "release"
     and .transcript_sha256 == $digest and .gate == "PASS"' "$PERF/v3-performance.json" >/dev/null
  python3 Scripts/check_v3_performance.py "$PERF/v3-performance.log" --files "$FILES" \
    --require-restore --require-resource-samples --require-disk-high-water
done
gh run download "$RUN" --repo "$GITHUB_REPOSITORY" --name "codetime-$TAG" --dir "$WORK"
NAME="CodeTime-${TAG#v}-macos-universal"
ZIP="$WORK/$NAME.zip"
DMG="$WORK/$NAME.dmg"
(cd "$WORK" && shasum -a 256 -c "$NAME.zip.sha256")
export EXPECTED_ARTIFACT_SHA="$(shasum -a 256 "$ZIP" | awk '{print $1}')"

git fetch origin +release-acceptance:refs/remotes/origin/release-acceptance
EVIDENCE="Docs/releases/$TAG-single-mac-evidence"
export SINGLE_MAC_ACCEPTANCE_REPORT="$WORK/acceptance.md"
export SINGLE_MAC_ACCEPTANCE_EVIDENCE_DIR="$WORK/evidence"
git show "origin/release-acceptance:Docs/releases/$TAG-single-mac-acceptance.md" > "$SINGLE_MAC_ACCEPTANCE_REPORT"
mkdir "$SINGLE_MAC_ACCEPTANCE_EVIDENCE_DIR"
git archive origin/release-acceptance "$EVIDENCE" \
  | tar -x -C "$SINGLE_MAC_ACCEPTANCE_EVIDENCE_DIR" --strip-components=3
./Scripts/require_single_mac_acceptance.sh "$TAG"

ditto -x -k "$ZIP" "$WORK/zip"
APP="$WORK/zip/CodeTime.app"
./Scripts/validate_entitlements.sh "$APP"
codesign --verify --strict "$DMG"
xcrun stapler validate "$APP"
xcrun stapler validate "$DMG"
spctl --assess --type execute --verbose=2 "$APP"
spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
lipo -verify_arch arm64 x86_64 "$APP/Contents/MacOS/CodeTime"
lipo -verify_arch arm64 x86_64 "$APP/Contents/Resources/Kopia/kopia"
hdiutil verify "$DMG"
mkdir "$MOUNT"
hdiutil attach -readonly -nobrowse -mountpoint "$MOUNT" "$DMG"
MOUNTED=1
codesign --verify --deep --strict "$MOUNT/CodeTime.app"
cmp "$APP/Contents/MacOS/CodeTime" "$MOUNT/CodeTime.app/Contents/MacOS/CodeTime"
cmp "$APP/Contents/Resources/Kopia/kopia" "$MOUNT/CodeTime.app/Contents/Resources/Kopia/kopia"
hdiutil detach "$MOUNT" -quiet
MOUNTED=0

NOTES="$WORK/release-notes.md"
cat "Docs/releases/$TAG.md" > "$NOTES"
printf '\nZIP 中的应用与 DMG 均已通过公证票据和 Gatekeeper 校验。\n' | tee -a "$NOTES"

gh release create "$TAG" --repo "$GITHUB_REPOSITORY" --verify-tag --prerelease \
  --target "$GITHUB_SHA" --title "CodeTime $TAG" --notes-file "$NOTES" \
  "$ZIP" "$ZIP.sha256" "$DMG"
