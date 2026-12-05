#!/bin/bash
set -euo pipefail
# CI diagnostics: full command trace when requested (CODETIME_PKG_TRACE=1).
[ -n "${CODETIME_PKG_TRACE:-}" ] && set -x
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

VERSION="$(awk -F'"' '/MARKETING_VERSION:/ {print $2; exit}' project.yml)"
VERSION="${VERSION:-1.0.0}"
TAG="${TAG:-}"
if [ -n "$TAG" ] && [[ "$TAG" == "v${VERSION}-"* ]]; then
  PRERELEASE_ID="${TAG#v${VERSION}-}"
else
  PRERELEASE_ID="${PRERELEASE_ID:-beta.1}"
fi
TAG="${TAG:-v${VERSION}-${PRERELEASE_ID}}"
if [[ "$TAG" != *"-beta."* && "$TAG" != *"-rc."* ]]; then
  echo "package_beta.sh 只用于 beta/rc 预发布，收到 tag: $TAG" >&2
  exit 1
fi
DIST="$ROOT/dist"
STAGE="$DIST/Temvra-beta"
NAME="Temvra-${VERSION}-${PRERELEASE_ID}-macos-universal"
NOTARY_MODE=""
NOTARY_ARGS=()
NOTARY_KEY_TMP=""

cleanup_notary_key() {
  if [ -n "$NOTARY_KEY_TMP" ]; then
    rm -f "$NOTARY_KEY_TMP"
    NOTARY_KEY_TMP=""
  fi
}
trap cleanup_notary_key EXIT

configure_notarization() {
  NOTARY_ARGS=()
  NOTARY_PROFILE="${NOTARY_PROFILE:-codetime-notary}"
  if xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
    NOTARY_MODE="profile"
    NOTARY_ARGS=(--keychain-profile "$NOTARY_PROFILE")
    return
  fi

  local key_path="${APPLE_API_KEY_PATH:-}"
  if [ -n "${APPLE_API_KEY_BASE64:-}" ] && [ -n "${APPLE_API_KEY_ID:-}" ] && [ -n "${APPLE_API_ISSUER:-}" ]; then
    NOTARY_KEY_TMP="$(mktemp "${TMPDIR:-/tmp}/codetime-notary-key.XXXXXX")"
    chmod 600 "$NOTARY_KEY_TMP"
    printf '%s' "$APPLE_API_KEY_BASE64" | base64 -D > "$NOTARY_KEY_TMP"
    key_path="$NOTARY_KEY_TMP"
  fi
  if [ -n "$key_path" ] && [ -n "${APPLE_API_KEY_ID:-}" ] && [ -n "${APPLE_API_ISSUER:-}" ]; then
    [ -f "$key_path" ] || { echo "APPLE_API_KEY_PATH does not exist" >&2; exit 1; }
    NOTARY_MODE="api-key"
    NOTARY_ARGS=(--key "$key_path" --key-id "$APPLE_API_KEY_ID" --issuer "$APPLE_API_ISSUER")
    return
  fi

  if [ -n "${APPLE_ID:-}" ] && [ -n "${NOTARY_PASSWORD:-}" ]; then
    NOTARY_MODE="apple-id"
    NOTARY_ARGS=(--apple-id "$APPLE_ID" --password "$NOTARY_PASSWORD")
    return
  fi

  if command -v asc >/dev/null 2>&1 && asc notarization list --limit 1 >/dev/null 2>&1; then
    NOTARY_MODE="asc"
  fi
}

submit_notarization() {
  local file="$1"
  if [ "$NOTARY_MODE" = "asc" ]; then
    asc notarization submit --file "$file" --wait
  else
    xcrun notarytool submit "$file" "${NOTARY_ARGS[@]}" \
      --team-id "${DEVELOPMENT_TEAM:-U8U443D7ZL}" --wait
  fi
}

if [ ! -x "$ROOT/Resources/Kopia/kopia" ]; then
  "$ROOT/Scripts/fetch_kopia.sh"
fi

# Developer ID discovery (OrbSleepManager pattern): when the identity exists the
# beta is Developer ID signed, notarized and stapled; otherwise ad-hoc and
# clearly marked UNSIGNED.
DEVID="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Developer ID Application:.*\)"/\1/p' | head -1)"
SIGNED_NOTE="UNSIGNED（ad-hoc）"
STORAGE_NOTE="本构建使用本地镜像。真实 iCloud 同步需要另行签名并注册容器。"
SIGN_OVERRIDE=()
if [ -n "$DEVID" ]; then
  echo "==> Developer ID found: ${DEVID}（将签名并公证）"
  SIGN_OVERRIDE=(
    CODE_SIGN_STYLE=Manual
    CODE_SIGN_IDENTITY="$DEVID"
    DEVELOPMENT_TEAM="${DEVELOPMENT_TEAM:-U8U443D7ZL}"
    ENABLE_HARDENED_RUNTIME=YES
    OTHER_CODE_SIGN_FLAGS=--timestamp
  )
  SIGNED_NOTE="Developer ID: $DEVID"
else
  echo "==> no Developer ID identity; ad-hoc build（未公证）"
fi
if [ "${CODETIME_REQUIRE_NOTARIZATION:-0}" = "1" ] && [ -z "$DEVID" ]; then
  echo "Beta 候选必须使用 Developer ID 签名并公证" >&2
  exit 1
fi

# CT-140: a beta package that can actually exercise iCloud. The Beta config ships
# EMPTY entitlements on purpose (ad-hoc builds must not claim iCloud), so real
# two-Mac acceptance needs an explicitly opted-in build that signs the Beta
# configuration with the Release (iCloud) entitlements and a Developer ID profile.
if [ "${CODETIME_BETA_ICLOUD:-0}" = "1" ]; then
  if [ -z "$DEVID" ]; then
    echo "CODETIME_BETA_ICLOUD=1 需要 Developer ID 身份；当前构建没有，终止。" >&2
    exit 1
  fi
  if [ -z "${PROVISIONING_PROFILE_SPECIFIER:-}" ]; then
    echo "CODETIME_BETA_ICLOUD=1 需要 PROVISIONING_PROFILE_SPECIFIER（含 iCloud 容器的 Developer ID 描述文件）；终止。" >&2
    echo "  先运行 Scripts/setup_apple_provisioning.sh 并把描述文件安装到本机。" >&2
    exit 1
  fi
  # BetaICloud resolves this custom setting only on the app target. Global
  # entitlements or provisioning settings would also affect SwiftPM targets.
  SIGN_OVERRIDE+=(
    CODETIME_PROVISIONING_PROFILE="$PROVISIONING_PROFILE_SPECIFIER"
  )
  SIGNED_NOTE="$SIGNED_NOTE · iCloud 已启用（验收构建）"
  STORAGE_NOTE="本候选包启用了 App Sandbox 和 iCloud 容器权限。真实上传及恢复结果见候选包验收报告。"
  echo "==> iCloud beta：使用 Release entitlements + 描述文件 $PROVISIONING_PROFILE_SPECIFIER"
fi

CONFIGURATION="Beta"
if [ "${CODETIME_BETA_ICLOUD:-0}" = "1" ]; then
  CONFIGURATION="BetaICloud"
fi

xcodegen generate
rm -rf "$DIST" .build/Beta
xcodebuild \
  -project CodeTime.xcodeproj \
  -scheme Temvra \
  -configuration "$CONFIGURATION" \
  CODETIME_SOURCE_COMMIT="$(git rev-parse HEAD)" \
  TEMVRA_RELEASE_VERSION="$VERSION-$PRERELEASE_ID" \
  -derivedDataPath .build/Beta \
  ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO \
  "${SIGN_OVERRIDE[@]:+${SIGN_OVERRIDE[@]}}" \
  build

APP=".build/Beta/Build/Products/$CONFIGURATION/Temvra.app"
[ -d "$APP" ] || { echo "missing built app: $APP" >&2; exit 1; }
UPDATER="$APP/Contents/Library/LoginItems/TemvraUpdater.app/Contents/MacOS/TemvraUpdater"
[ -x "$UPDATER" ] || { echo "missing embedded online updater: $UPDATER" >&2; exit 1; }
codesign --verify --strict "$UPDATER" \
  || { echo "embedded online updater signature is invalid" >&2; exit 1; }
UPDATER_ARCHS="$(/usr/bin/lipo -archs "$UPDATER" 2>/dev/null || true)"
[[ "$UPDATER_ARCHS" == *arm64* && "$UPDATER_ARCHS" == *x86_64* ]] \
  || { echo "embedded online updater is not universal: $UPDATER_ARCHS" >&2; exit 1; }
PLIST_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
[ "$PLIST_VERSION" = "$VERSION" ] || {
  echo "版本不一致：project.yml=$VERSION Info.plist=$PLIST_VERSION" >&2
  exit 1
}
"$ROOT/Scripts/validate_entitlements.sh"
# CT-127-era CI diagnostics: a silent codesign --verify failure on runners is
# undiagnosable from logs alone; print the bundle's signature state on failure.
if ! codesign --verify --deep --strict "$APP" 2>/tmp/codetime-codesign.err; then
  echo "==> codesign --verify --deep --strict FAILED:" >&2
  cat /tmp/codetime-codesign.err >&2 || true
  codesign -dv "$APP" 2>&1 | head -6 >&2 || true
  echo "==> nested binaries:" >&2
  codesign --verify --deep --strict --verbose=1 "$APP" 2>&1 | tail -20 >&2 || true
  exit 1
fi
xattr -cr "$APP" 2>/dev/null || true

mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/Temvra.app"
cat > "$STAGE/README.txt" <<README
Temvra ${VERSION} ${PRERELEASE_ID}
====================================

这是开发者预览版，不是稳定版。请勿把它作为唯一的代码备份。

安装
----
1. 把 Temvra.app 拖到「应用程序」。
2. 首次打开如被 Gatekeeper 拦截：右键 → 打开，或执行
   xattr -dr com.apple.quarantine /Applications/Temvra.app
3. 首次启动会生成恢复密钥，请立即离线保存。

本构建的限制
------------
- ${SIGNED_NOTE}
- ${STORAGE_NOTE}
- 云端清理、iCloud 逐出文件、上传确认等仍有已知问题，详见 Release Notes。
- 不要在没有其他备份的情况下备份唯一副本。
README

rm -f "$DIST/$NAME.zip" "$DIST/$NAME.zip.sha256" "$DIST/$NAME.dmg"
create_beta_zip() {
  rm -f "$DIST/$NAME.zip"
  # Keep extended attributes and resource forks out of the ZIP. Compatible zip
  # readers otherwise materialize AppleDouble `._*` entries inside the signed
  # bundle and invalidate its code signature after extraction.
  /usr/bin/ditto --norsrc --noextattr -c -k --keepParent \
    "$STAGE/Temvra.app" "$DIST/$NAME.zip"
  (cd "$DIST" && shasum -a 256 "$NAME.zip" > "$NAME.zip.sha256")
}

create_beta_zip

create_beta_dmg() {
  local app_kib image_kib
  # APFS can report fewer allocated blocks than the bundle needs when copied.
  # Allow room for the copied files and HFS+ metadata, including the large Kopia binary.
  app_kib="$(/usr/bin/du -skA "$STAGE/Temvra.app" | awk '{print $1}')"
  image_kib=$((app_kib + app_kib / 4 + 64 * 1024))
  hdiutil create -size "${image_kib}k" -fs HFS+ \
    -volname "Temvra ${VERSION} ${PRERELEASE_ID}" \
    -srcfolder "$STAGE/Temvra.app" -ov -format UDZO "$DIST/$NAME.dmg"
}

# DMG for drag-and-drop install, verified by a read-only mount.
create_beta_dmg
hdiutil verify "$DIST/$NAME.dmg"
MOUNT_CHECK="$(mktemp -d /tmp/codetime-dmg.XXXXXX)"
if diskutil image attach --readOnly --mountOptions nobrowse --mountPoint "$MOUNT_CHECK" "$DIST/$NAME.dmg"; then
  [ -d "$MOUNT_CHECK/Temvra.app" ] || { echo "DMG does not contain Temvra.app" >&2; hdiutil detach "$MOUNT_CHECK" -quiet || true; exit 1; }
  if ! codesign --verify --deep --strict "$MOUNT_CHECK/Temvra.app"; then
    hdiutil detach "$MOUNT_CHECK" -quiet || true
    exit 1
  fi
  hdiutil detach "$MOUNT_CHECK" -quiet
  echo "  ok  DMG contains a signature-valid Temvra.app"
else
  echo "DMG mount verification failed" >&2
  exit 1
fi
rmdir "$MOUNT_CHECK" 2>/dev/null || true

# Notarize + staple when Developer ID signed. Use the first live credential:
# a keychain profile, an App Store Connect API key, Apple ID/password, or the
# locally authenticated asc credential.
if [ -n "$DEVID" ]; then
  # Do not include notary credentials in diagnostic traces.
  { set +x; } 2>/dev/null
  configure_notarization
  if [ -z "$NOTARY_MODE" ]; then
    if [ "${CODETIME_REQUIRE_NOTARIZATION:-0}" = "1" ]; then
      echo "Beta 候选缺少公证凭据，无法生成候选安装包" >&2
      exit 1
    fi
    echo "未找到公证凭据，跳过公证（产物为 Developer ID 签名但未公证）" >&2
  fi
  if [ -n "$NOTARY_MODE" ]; then
    echo "==> notarization credential: $NOTARY_MODE"
    echo "==> notarizing app"
    submit_notarization "$DIST/$NAME.zip"
    xcrun stapler staple "$STAGE/Temvra.app"
    xcrun stapler validate "$STAGE/Temvra.app"
    create_beta_zip
    echo "==> re-building DMG from stapled app and notarizing it"
    rm -f "$DIST/$NAME.dmg"
    create_beta_dmg
    hdiutil verify -quiet "$DIST/$NAME.dmg"
    codesign --force --sign "$DEVID" --timestamp "$DIST/$NAME.dmg"
    codesign --verify --strict "$DIST/$NAME.dmg"
    submit_notarization "$DIST/$NAME.dmg"
    xcrun stapler staple "$DIST/$NAME.dmg"
    xcrun stapler validate "$DIST/$NAME.dmg"
    echo "  ok  app 与 DMG 均已公证并 staple"
  fi
fi

(cd "$DIST" && shasum -a 256 "$NAME.dmg" > "$NAME.dmg.sha256")

echo
echo "artifact: $DIST/$NAME.zip"
echo "artifact: $DIST/$NAME.dmg"
echo "sha256:   $(cat "$DIST/$NAME.zip.sha256")"
echo "sha256:   $(cat "$DIST/$NAME.dmg.sha256")"
echo "tag:      $TAG"
echo "verify:"
unzip -l "$DIST/$NAME.zip" | sed -n '1,12p'
