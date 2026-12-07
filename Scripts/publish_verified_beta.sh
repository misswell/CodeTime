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

gh api "repos/$GITHUB_REPOSITORY/actions/runs/$RUN" | jq -e --arg sha "$GITHUB_SHA" \
  'select(.head_sha == $sha and .conclusion == "success" and .name == "Release Temvra")' >/dev/null \
  || { echo "Candidate run does not match the build commit" >&2; exit 1; }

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
  # Find the report by name prefix, not by `run_attempt`.
  #
  # A GitHub run's `run_attempt` counts EVERY job rerun in that run, but a
  # performance report is only produced by the attempt that actually ran the
  # benchmark. Beta 18 hit exactly this: the `beta` job was rerun for macOS
  # runner capacity, so `run_attempt` reached 3 and then 5 while the report
  # stayed at `-1`. Pinning the artifact name to the current attempt made the
  # publish step fail with "missing 100000-file performance report" even though
  # a valid report existed. The report itself already carries `run_id` and
  # `commit`, which identify it unambiguously; `run_attempt` adds nothing.
  PREFIX="codetime-v3-performance-$FILES-$RUN-"
  # `gh api --jq` forwards only the filter (no `--arg`), so the prefix is
  # spliced in as a jq string literal. It is built from digits and a fixed
  # ASCII prefix, never from user input.
  ARTIFACT="$(gh api "repos/$GITHUB_REPOSITORY/actions/runs/$RUN/artifacts" \
    --jq "[.artifacts[] | select(.name | startswith(\"$PREFIX\")) | select(.expired | not)] | sort_by(.created_at) | last | .name")"
  if [ -z "$ARTIFACT" ] || [ "$ARTIFACT" = "null" ]; then
    if [ "$FILES" = "1000000" ]; then
      # Release candidates run the 100k scenario unless full_scale was requested.
      echo "million-file performance report not part of this candidate; skipped"
      continue
    fi
    echo "missing 100000-file performance report" >&2
    exit 1
  fi
  echo "performance report: $ARTIFACT"
  if ! gh run download "$RUN" --repo "$GITHUB_REPOSITORY" --name "$ARTIFACT" --dir "$PERF" 2>/dev/null; then
    echo "could not download performance report $ARTIFACT" >&2
    exit 1
  fi
  DIGEST="$(shasum -a 256 "$PERF/v3-performance.log" | awk '{print $1}')"
  # The attempt that produced the report is whatever the report itself records;
  # it is not compared against the run's current attempt.
  jq -e --arg sha "$GITHUB_SHA" --arg run "$RUN" --arg digest "$DIGEST" \
    '.commit == $sha and .run_id == $run and .configuration == "release"
     and .transcript_sha256 == $digest and .gate == "PASS"' "$PERF/v3-performance.json" >/dev/null
  python3 Scripts/check_v3_performance.py "$PERF/v3-performance.log" --files "$FILES" \
    --require-restore --require-resource-samples --require-disk-high-water
done
gh run download "$RUN" --repo "$GITHUB_REPOSITORY" --name "codetime-$TAG" --dir "$WORK"
NAME="Temvra-${TAG#v}-macos-universal"
ZIP="$WORK/$NAME.zip"
DMG="$WORK/$NAME.dmg"
(cd "$WORK" && shasum -a 256 -c "$NAME.zip.sha256")
(cd "$WORK" && shasum -a 256 -c "$NAME.dmg.sha256")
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
APP="$WORK/zip/Temvra.app"
./Scripts/validate_entitlements.sh "$APP"
codesign --verify --strict "$DMG"
xcrun stapler validate "$APP"
xcrun stapler validate "$DMG"
spctl --assess --type execute --verbose=2 "$APP"
spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
verify_arch() {
  local binary="$1"
  for architecture in arm64 x86_64; do
    lipo "$binary" -verify_arch "$architecture"
  done
}

verify_arch "$APP/Contents/MacOS/Temvra"
verify_arch "$APP/Contents/Resources/Kopia/kopia"
verify_arch "$APP/Contents/Library/LoginItems/TemvraUpdater.app/Contents/MacOS/TemvraUpdater"
hdiutil verify "$DMG"
mkdir "$MOUNT"
hdiutil attach -readonly -nobrowse -mountpoint "$MOUNT" "$DMG"
MOUNTED=1
codesign --verify --deep --strict "$MOUNT/Temvra.app"
cmp "$APP/Contents/MacOS/Temvra" "$MOUNT/Temvra.app/Contents/MacOS/Temvra"
cmp "$APP/Contents/Resources/Kopia/kopia" "$MOUNT/Temvra.app/Contents/Resources/Kopia/kopia"
cmp "$APP/Contents/Library/LoginItems/TemvraUpdater.app/Contents/MacOS/TemvraUpdater" \
  "$MOUNT/Temvra.app/Contents/Library/LoginItems/TemvraUpdater.app/Contents/MacOS/TemvraUpdater"
hdiutil detach "$MOUNT" -quiet
MOUNTED=0

NOTES="$WORK/release-notes.md"
cat "Docs/releases/$TAG.md" > "$NOTES"
printf '\nZIP 中的应用与 DMG 均已通过公证票据和 Gatekeeper 校验。\n' | tee -a "$NOTES"

gh release create "$TAG" --repo "$GITHUB_REPOSITORY" --verify-tag --prerelease \
  --target "$GITHUB_SHA" --title "Temvra $TAG" --notes-file "$NOTES" \
  "$ZIP" "$ZIP.sha256" "$DMG" "$DMG.sha256"
