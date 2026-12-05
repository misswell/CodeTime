#!/bin/bash
# Stable release: Developer ID signature, Hardened Runtime, App Sandbox and
# mandatory notarization + stapling. Pre-releases use package_beta.sh.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

CHANNEL="${CODETIME_RELEASE_CHANNEL:-stable}"
if [ "$CHANNEL" != "stable" ]; then
  echo "package_release.sh 只用于 stable；$CHANNEL 请使用 package_beta.sh" >&2
  exit 1
fi

: "${DEVELOPMENT_TEAM:?请设置 DEVELOPMENT_TEAM}"

# Resolve the first live notarization credential. A profile name alone is not
# evidence of availability.
NOTARY_MODE=""
NOTARY_ARGS=()
NOTARY_KEY_TMP=""
NOTARY_PROFILE="${NOTARY_PROFILE:-codetime-notary}"

cleanup_notary_key() {
  if [ -n "$NOTARY_KEY_TMP" ]; then
    rm -f "$NOTARY_KEY_TMP"
    NOTARY_KEY_TMP=""
  fi
}
trap cleanup_notary_key EXIT

if xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
  echo "notarization credential: keychain profile '$NOTARY_PROFILE' (live)"
  NOTARY_MODE="profile"
  NOTARY_ARGS=(--keychain-profile "$NOTARY_PROFILE")
else
  NOTARY_KEY_PATH="${APPLE_API_KEY_PATH:-}"
  if [ -n "${APPLE_API_KEY_BASE64:-}" ] && [ -n "${APPLE_API_KEY_ID:-}" ] && [ -n "${APPLE_API_ISSUER:-}" ]; then
    NOTARY_KEY_TMP="$(mktemp "${TMPDIR:-/tmp}/codetime-notary-key.XXXXXX")"
    chmod 600 "$NOTARY_KEY_TMP"
    printf '%s' "$APPLE_API_KEY_BASE64" | base64 -D > "$NOTARY_KEY_TMP"
    NOTARY_KEY_PATH="$NOTARY_KEY_TMP"
  fi
  if [ -n "$NOTARY_KEY_PATH" ] && [ -n "${APPLE_API_KEY_ID:-}" ] && [ -n "${APPLE_API_ISSUER:-}" ]; then
    [ -f "$NOTARY_KEY_PATH" ] || { echo "APPLE_API_KEY_PATH does not exist" >&2; exit 1; }
    echo "notarization credential: App Store Connect API key"
    NOTARY_MODE="api-key"
    NOTARY_ARGS=(--key "$NOTARY_KEY_PATH" --key-id "$APPLE_API_KEY_ID" --issuer "$APPLE_API_ISSUER")
  elif [ -n "${APPLE_ID:-}" ] && [ -n "${NOTARY_PASSWORD:-}" ]; then
    echo "notarization credential: APPLE_ID/NOTARY_PASSWORD env"
    NOTARY_MODE="apple-id"
    NOTARY_ARGS=(--apple-id "$APPLE_ID" --password "$NOTARY_PASSWORD")
  elif command -v asc >/dev/null 2>&1 && asc notarization list --limit 1 >/dev/null 2>&1; then
    echo "notarization credential: authenticated asc"
    NOTARY_MODE="asc"
  else
    echo "未找到可用的公证凭据。任选其一配置：" >&2
    echo "  xcrun notarytool store-credentials $NOTARY_PROFILE --apple-id <apple-id> --team-id $DEVELOPMENT_TEAM" >&2
    echo "  或导出 APPLE_API_KEY_PATH / APPLE_API_KEY_ID / APPLE_API_ISSUER" >&2
    echo "  或导出 APPLE_ID / NOTARY_PASSWORD 环境变量" >&2
    exit 1
  fi
fi
[ -n "${TEAM_ID:-}" ] && DEVELOPMENT_TEAM="$TEAM_ID"
if [ "$NOTARY_MODE" != "asc" ]; then
  NOTARY_ARGS+=(--team-id "$DEVELOPMENT_TEAM")
fi

submit_notarization() {
  local file="$1"
  if [ "$NOTARY_MODE" = "asc" ]; then
    asc notarization submit --file "$file" --wait
  else
    xcrun notarytool submit "$file" "${NOTARY_ARGS[@]}" --wait
  fi
}

if ! security find-identity -v -p codesigning | grep -q "Developer ID Application"; then
  echo "未找到 Developer ID Application 证书，stable 发布终止。" >&2
  exit 1
fi

VERSION="$(awk -F'"' '/MARKETING_VERSION:/ {print $2; exit}' project.yml)"
VERSION="${VERSION:-1.0.0}"
TAG="${TAG:-v${VERSION}}"
if [[ "$TAG" != "v${VERSION}" ]]; then
  echo "tag $TAG 不是稳定版本 v${VERSION}" >&2
  exit 1
fi
DIST="$ROOT/dist"
NAME="Temvra-${VERSION}-macos-universal"
APP=".build/Temvra.xcarchive/Products/Applications/Temvra.app"

"$ROOT/Scripts/fetch_kopia.sh"
xcodegen generate
rm -rf "$DIST" .build/Temvra.xcarchive .build/DerivedData
mkdir -p "$DIST"

# A Developer ID build with iCloud entitlements REQUIRES a Developer ID
# provisioning profile. Without it xcodebuild aborts with "requires a
# provisioning profile with the iCloud feature"; fail earlier and clearer.
if grep -q "com.apple.developer.icloud-services" Apps/CodeTime/CodeTime.entitlements \
   && [ -z "${PROVISIONING_PROFILE_SPECIFIER:-}" ]; then
  echo "CodeTime.entitlements 含 iCloud 能力，必须提供 Developer ID 描述文件。" >&2
  echo "  Developer ID 描述文件需要在 developer.apple.com 手动创建（含 iCloud 容器）。" >&2
  echo "  然后设置 PROVISIONING_PROFILE_SPECIFIER（描述文件名称）后重试。" >&2
  exit 1
fi

PROFILE_ARGS=()
if [ -n "${PROVISIONING_PROFILE_SPECIFIER:-}" ]; then
  PROFILE_ARGS=(PROVISIONING_PROFILE_SPECIFIER="$PROVISIONING_PROFILE_SPECIFIER")
fi

xcodebuild \
  -project CodeTime.xcodeproj \
  -scheme Temvra \
  -configuration Release \
  -derivedDataPath .build/DerivedData \
  -archivePath .build/Temvra.xcarchive \
  -allowProvisioningUpdates \
  TEMVRA_RELEASE_VERSION="$VERSION" \
  DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY="Developer ID Application" \
  "${PROFILE_ARGS[@]:+${PROFILE_ARGS[@]}}" \
  archive

[ -d "$APP" ] || { echo "缺少构建产物: $APP" >&2; exit 1; }

"$ROOT/Scripts/validate_entitlements.sh" "$APP" \
  || { echo "签名或 entitlement 校验失败" >&2; exit 1; }

ZIP="$DIST/$NAME.zip"
/usr/bin/ditto --norsrc --noextattr -c -k --keepParent "$APP" "$ZIP"

echo "提交公证…"
submit_notarization "$ZIP"

# Staple the app first, then rebuild the DMG from the stapled app so the copy a
# user drags out of the DMG carries its own ticket (AgentSpace pattern).
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"

rm -f "$ZIP" "$DIST/$NAME.dmg"
/usr/bin/ditto --norsrc --noextattr -c -k --keepParent "$APP" "$ZIP"
(cd "$DIST" && shasum -a 256 "$NAME.zip" > "$NAME.zip.sha256")

DMG="$DIST/$NAME.dmg"
hdiutil create -quiet -volname "Temvra ${VERSION}" \
  -srcfolder "$APP" -ov -format UDZO "$DMG"
hdiutil verify -quiet "$DMG"
submit_notarization "$DMG"
xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"
(cd "$DIST" && shasum -a 256 "$NAME.dmg" > "$NAME.dmg.sha256")

"$ROOT/Scripts/verify_release.sh" "$ZIP"

echo
echo "artifact: $ZIP"
echo "artifact: $DMG"
echo "sha256:   $(cat "$ZIP.sha256")"
echo "sha256:   $(cat "$DMG.sha256")"
echo "tag:      $TAG"
unzip -l "$ZIP" | head -12
