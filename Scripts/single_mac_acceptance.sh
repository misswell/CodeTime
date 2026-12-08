#!/bin/bash
# Single-Mac iCloud acceptance evidence tool (revised scope).
#
# Scope: one Mac + iCloud Drive. No second Mac is required or accepted as a
# release blocker. Multi-device acceptance is deliberately outside this gate.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

fail() { echo "FAIL: $*" >&2; exit 1; }
usage() {
  echo "usage: $0 run|collect|report …" >&2
  exit 2
}

cmd="${1:-}"; shift || true
case "$cmd" in
  collect)
    [ "$#" -eq 4 ] || fail "usage: $0 collect <candidate.zip> <commit> <runtime.log> <evidence-dir>"
    candidate="$1"; commit="$2"; transcript="$3"; evidence="$4"
    sha="$(shasum -a 256 "$candidate" | awk '{print $1}')"
    python3 "$ROOT/Scripts/check_single_mac_evidence.py" --collect "$transcript" "$evidence" "$sha" "$commit"
    ;;

  run)
    [ "$#" -eq 3 ] || fail "usage: $0 run <candidate.zip> <commit> <new-run-directory>"
    candidate="$1"; commit="$2"; output="$3"
    [[ "$commit" =~ ^[a-f0-9]{40}$ ]] || fail "commit must be a 40-character Git SHA"
    mkdir "$output"
    # The signed, sandboxed candidate creates its own workspace inside its
    # container. The invoking shell usually cannot create that sandbox path.
    run_parent="${CODETIME_ACCEPTANCE_RUN_TMPDIR:-$HOME/Library/Containers/com.codetime.app/Data/tmp}"
    scratch="$run_parent/codetime-release-acceptance-run.$(uuidgen | tr -d '-')"
    app_scratch="$(mktemp -d "${CODETIME_ACCEPTANCE_APP_TMPDIR:-${TMPDIR:-/tmp}}/codetime-release-acceptance-app.XXXXXXXX")"
    cleanup() {
      if [ "${CODETIME_ACCEPTANCE_KEEP_RUN:-0}" = "1" ]; then
        echo "kept acceptance workspace: $scratch" >> "${log:-/dev/null}" 2>/dev/null || true
      else
        if [ -x "${bin:-}" ]; then
          "$bin" --icloud-release-acceptance cleanup "$scratch" >> "$log" 2>&1 || true
        fi
        rm -rf "$scratch" 2>/dev/null || true
      fi
      rm -rf "$app_scratch"
    }
    trap cleanup EXIT
    /usr/bin/ditto --norsrc --noextattr -x -k "$candidate" "$app_scratch"
    app="$app_scratch/Temvra.app"
    bin="$app/Contents/MacOS/Temvra"
    codesign --verify --deep --strict "$app"
    export CODETIME_ACCEPTANCE_CANDIDATE_SHA="$(shasum -a 256 "$candidate" | awk '{print $1}')"
    export CODETIME_ACCEPTANCE_COMMIT="$commit"
    log="$output/runtime.log"
    "$bin" --icloud-release-acceptance backup "$scratch" > "$log" 2>&1 \
      || { cat "$log" >&2; fail "iCloud backup run failed"; }
    crash_status=0
    "$bin" --icloud-release-acceptance crash "$scratch" >> "$log" 2>&1 || crash_status=$?
    [ "$crash_status" -eq 137 ] || { cat "$log" >&2; fail "expected SIGKILL during upload, got $crash_status"; }
    "$bin" --icloud-release-acceptance verify "$scratch" >> "$log" 2>&1 \
      || { cat "$log" >&2; fail "iCloud verification run failed"; }
    bash "$0" collect "$candidate" "$commit" "$log" "$output/evidence"
    ;;

  # Reuse evidence for a byte-identical candidate instead of re-running the suite.
  #
  # The 13-scenario suite uploads to iCloud, evicts, restores and runs GC: it
  # takes 5-8 minutes and needs a working network. If the candidate zip hashes
  # to the same value as an already-accepted one, the binary the scenarios
  # exercised is identical, so the evidence still describes this artifact. The
  # SHA is the binding: a different build fails this check and must be run.
  reuse)
    [ "$#" -eq 3 ] || fail "usage: $0 reuse <candidate.zip> <commit> <new-run-directory>"
    candidate="$1"; commit="$2"; output="$3"
    [[ "$commit" =~ ^[a-f0-9]{40}$ ]] || fail "commit must be a 40-character Git SHA"
    sha="$(shasum -a 256 "$candidate" | awk '{print $1}')"
    mkdir "$output"
    mkdir "$output/evidence"
    git -C "$ROOT" fetch origin release-acceptance --quiet 2>/dev/null || true
    reused=""
    for report in $(git -C "$ROOT" ls-tree -r --name-only origin/release-acceptance 2>/dev/null \
                      | grep -E '^Docs/releases/.*-single-mac-acceptance\.md$'); do
      tag="$(basename "$report" -single-mac-acceptance.md)"
      evidence_dir="Docs/releases/${tag}-single-mac-evidence"
      recorded="$(git -C "$ROOT" show "origin/release-acceptance:$report" 2>/dev/null \
                    | sed -n 's/^- Candidate Artifact SHA-256：//p' | head -1)"
      [ "$recorded" = "$sha" ] || continue
      git -C "$ROOT" archive origin/release-acceptance "$evidence_dir" 2>/dev/null \
        | tar -x -C "$output/evidence" --strip-components=3 || continue
      [ -f "$output/evidence/runtime.log" ] || continue
      reused="$tag"
      break
    done
    if [ -z "$reused" ]; then
      rm -rf "$output"
      fail "no accepted evidence matches this candidate ($sha); run the suite"
    fi
    python3 "$ROOT/Scripts/check_single_mac_evidence.py" "$output/evidence" "$sha" "$commit" \
      || { rm -rf "$output"; fail "reused evidence does not validate against this candidate"; }
    echo "reused evidence from $reused for candidate $sha"
    ;;

  report)
    EVIDENCE_DIR=""; TAG=""; COMMIT=""; SHA=""; NAME=""; RUN=""; OPERATOR=""; OUT=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --evidence-dir) EVIDENCE_DIR="$2"; shift 2 ;;
        --tag) TAG="$2"; shift 2 ;;
        --commit) COMMIT="$2"; shift 2 ;;
        --candidate-sha) SHA="$2"; shift 2 ;;
        --candidate-name) NAME="$2"; shift 2 ;;
        --run) RUN="$2"; shift 2 ;;
        --operator) OPERATOR="$2"; shift 2 ;;
        --out) OUT="$2"; shift 2 ;;
        *) usage ;;
      esac
    done
    for required in EVIDENCE_DIR TAG COMMIT SHA NAME RUN OPERATOR OUT; do
      [ -n "${!required}" ] || fail "$required is required"
    done
    python3 "$ROOT/Scripts/check_single_mac_evidence.py" "$EVIDENCE_DIR" "$SHA" "$COMMIT" \
      || fail "单机 iCloud 场景证据不完整"
    DIGEST="$(python3 "$ROOT/Scripts/check_single_mac_evidence.py" --hash "$EVIDENCE_DIR")"
    python3 - "$EVIDENCE_DIR" "$TAG" "$COMMIT" "$SHA" "$NAME" "$RUN" "$OPERATOR" "$OUT" "$DIGEST" <<'PY'
import glob, json, os, sys, datetime
(directory, tag, commit, sha, name, run, operator, out, digest) = sys.argv[1:10]
entries = []
for path in sorted(glob.glob(os.path.join(directory, "*.json"))):
    entries.append(json.load(open(path)))
entries.sort(key=lambda e: e["scenario"])
host = entries[0]["host"]
device = entries[0]["device_id"]
app_version = entries[0]["app_version"]
when = datetime.datetime.now().astimezone().strftime("%Y-%m-%d %H:%M:%S %Z")
lines = [
 "# iCloud 单 Mac 验收记录",
 "",
 f"- 发布 tag：{tag}",
 f"- 构建 commit：{commit}",
 f"- Candidate Artifact：{name}",
 f"- Candidate Artifact SHA-256：{sha}",
 f"- Candidate Workflow Run：{run}",
 f"- Evidence SHA-256：{digest}",
 f"- 执行时间：{when}",
 f"- 执行人：{operator}",
 f"- Mac：{host} / 设备 {device} / App {app_version}",
 "",
 "## 范围声明",
 "",
 "本次发布只验收单 Mac + iCloud Drive；多设备能力不在本次发布范围内。",
 "",
 "## 场景与结果（由真实证据生成）",
 "",
 "| 场景 | 断言 | 结果 |",
 "|---|---|---|",
]
for entry in entries:
    assertions = ", ".join(f"{k}={v}" for k, v in sorted(entry["assertions"].items()))
    lines.append(f"| {entry['scenario']} | {assertions} | PASS |")
lines += [
 "",
 f"- 场景证据目录：{os.path.abspath(directory)}",
 "",
 "- 结果：PASS",
 "- 未通过项与原因：无",
 "",
]
with open(out, "w") as fh:
    fh.write("\n".join(lines))
print(f"wrote {out}")
PY
    ;;

  *) usage ;;
esac
