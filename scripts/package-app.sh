#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h:h}"
cd "$ROOT"
"$ROOT/scripts/sync-brand-assets.sh"
# Some toolchains record the deployment target as the SDK. macOS then draws the
# app in the style of that older system, so state the SDK that is really used.
LINK_PLATFORM=(
  -Xlinker -platform_version -Xlinker macos -Xlinker 15.0
  -Xlinker "$(xcrun --sdk macosx --show-sdk-version)"
)
swift build -c release "${LINK_PLATFORM[@]}"
BIN_DIR="$(swift build -c release "${LINK_PLATFORM[@]}" --show-bin-path)"

VERSION="${AURA_VERSION:-$(<"$ROOT/VERSION")}"
BUILD_NUMBER="${AURA_BUILD_NUMBER:-1}"
DISCORD_APPLICATION_ID="${AURA_DISCORD_APPLICATION_ID:-1525555974390153346}"

APP="$ROOT/Aura.app"
CONTENTS="$APP/Contents"
rm -rf "$APP"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources" "$CONTENTS/Frameworks"
cp "$BIN_DIR/Aura" "$CONTENTS/MacOS/Aura"
cp -R "$BIN_DIR/Sparkle.framework" "$CONTENTS/Frameworks/Sparkle.framework"
# SwiftPM may already embed this rpath; only add it when missing.
if ! otool -l "$CONTENTS/MacOS/Aura" | grep -q '@executable_path/../Frameworks'; then
  install_name_tool -add_rpath "@executable_path/../Frameworks" "$CONTENTS/MacOS/Aura"
fi
cp "$ROOT/brand/Aura.icns" "$CONTENTS/Resources/Aura.icns"
RESOURCE_BUNDLE="$BIN_DIR/Aura_Aura.bundle"
[[ -n "$RESOURCE_BUNDLE" && -d "$RESOURCE_BUNDLE" ]] || {
  echo "SwiftPM resource bundle was not produced" >&2
  exit 1
}
cp -R "$RESOURCE_BUNDLE" "$CONTENTS/Resources/Aura_Aura.bundle"
PACKAGED_RESOURCE_BUNDLE="$CONTENTS/Resources/Aura_Aura.bundle"
# Xcode 26's SwiftPM command-line build can emit a flat resource directory
# without bundle metadata. `Bundle.module` cannot open that directory and traps
# during launch. Preserve the flat resource layout while adding the minimum
# metadata Foundation needs to recognize it as a bundle.
if [[ ! -f "$PACKAGED_RESOURCE_BUNDLE/Contents/Info.plist" && ! -f "$PACKAGED_RESOURCE_BUNDLE/Info.plist" ]]; then
  plutil -create xml1 "$PACKAGED_RESOURCE_BUNDLE/Info.plist"
  plutil -insert CFBundleIdentifier -string fm.aura.Aura.resources "$PACKAGED_RESOURCE_BUNDLE/Info.plist"
  plutil -insert CFBundleName -string Aura_Aura "$PACKAGED_RESOURCE_BUNDLE/Info.plist"
  plutil -insert CFBundlePackageType -string BNDL "$PACKAGED_RESOURCE_BUNDLE/Info.plist"
  plutil -insert CFBundleInfoDictionaryVersion -string 6.0 "$PACKAGED_RESOURCE_BUNDLE/Info.plist"
fi
"$ROOT/scripts/generate-app-intents-metadata.sh" "$CONTENTS/Resources"
"$ROOT/scripts/build-widget.sh" "$CONTENTS/PlugIns"

plutil -create xml1 "$CONTENTS/Info.plist"
plutil -insert CFBundleName -string Aura "$CONTENTS/Info.plist"
plutil -insert CFBundleDisplayName -string Aura "$CONTENTS/Info.plist"
plutil -insert CFBundleIdentifier -string fm.aura.Aura "$CONTENTS/Info.plist"
plutil -insert CFBundleExecutable -string Aura "$CONTENTS/Info.plist"
plutil -insert CFBundlePackageType -string APPL "$CONTENTS/Info.plist"
plutil -insert CFBundleURLTypes -json '[{"CFBundleURLName":"fm.aura.Aura","CFBundleURLSchemes":["aura"],"CFBundleTypeRole":"Viewer"}]' "$CONTENTS/Info.plist"
plutil -insert CFBundleIconFile -string Aura "$CONTENTS/Info.plist"
plutil -insert CFBundleShortVersionString -string "$VERSION" "$CONTENTS/Info.plist"
plutil -insert CFBundleVersion -string "$BUILD_NUMBER" "$CONTENTS/Info.plist"
plutil -insert LSMinimumSystemVersion -string 15.0 "$CONTENTS/Info.plist"
plutil -insert NSAppleEventsUsageDescription -string "Aura reads the track currently playing in Apple Music. It does not control playback or modify your library." "$CONTENTS/Info.plist"
plutil -insert NSHumanReadableCopyright -string "Aura contributors" "$CONTENTS/Info.plist"
plutil -insert SUFeedURL -string "https://github.com/CoolColby23/Aura/releases/latest/download/appcast.xml" "$CONTENTS/Info.plist"
plutil -insert SUPublicEDKey -string "EBdOJMgejwIvsRqKDYymh1sKKNyr/e+W3XpeJyJ/cvE=" "$CONTENTS/Info.plist"
plutil -insert SUEnableAutomaticChecks -bool true "$CONTENTS/Info.plist"
plutil -insert SUAllowsAutomaticUpdates -bool true "$CONTENTS/Info.plist"

plutil -insert AURA_DISCORD_APPLICATION_ID -string "$DISCORD_APPLICATION_ID" "$CONTENTS/Info.plist"

if [[ "${AURA_SKIP_SIGNING:-0}" != "1" ]]; then
  SIGNING_IDENTITY="${AURA_SIGNING_IDENTITY:-}"
  if [[ -z "$SIGNING_IDENTITY" ]]; then
    # Use the identity hash rather than its display name. Keychains can contain
    # renewed certificates with identical names, which makes `codesign -s NAME`
    # ambiguous even though either certificate is otherwise valid.
    SIGNING_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Apple Development:/ { print $2; exit }' || true)"
  fi

  ENTITLEMENTS_FILE="$(mktemp -t aura-entitlements).plist"
  cp "$ROOT/Distribution.entitlements" "$ENTITLEMENTS_FILE"
  trap 'rm -f "$ENTITLEMENTS_FILE"' EXIT

  # Explicit ad-hoc: "-" or empty. CI always uses ad-hoc.
  if [[ -z "$SIGNING_IDENTITY" || "$SIGNING_IDENTITY" == "-" ]]; then
    # Ad-hoc signatures cannot use an iCloud key-value-store entitlement.
    /usr/libexec/PlistBuddy -c "Delete :com.apple.developer.ubiquity-kvstore-identifier" "$ENTITLEMENTS_FILE" 2>/dev/null || true
    codesign --force --deep --sign - "$CONTENTS/Frameworks/Sparkle.framework"
    codesign --force --sign - --entitlements "$ROOT/WidgetExtension/AuraWidget.entitlements" "$CONTENTS/PlugIns/AuraWidget.appex"
    codesign --force --sign - --entitlements "$ENTITLEMENTS_FILE" "$APP"
    codesign --verify --deep --strict --verbose=2 "$APP"
    echo "Ad-hoc signed (no paid Apple Developer account required)"
  else
    # Restricted app-group entitlements require matching explicit profiles.
    # Never silently ship a signed host with an unusable widget.
    : "${AURA_HOST_PROVISIONING_PROFILE:?Set matching host and widget provisioning profiles, or use AURA_SIGNING_IDENTITY=- for isolated package checks}"
    : "${AURA_WIDGET_PROVISIONING_PROFILE:?Set matching widget provisioning profile}"
    TEAM_IDENTIFIER="$(python3 "$ROOT/scripts/verify-widget-profiles.py" "$AURA_HOST_PROVISIONING_PROFILE" "$AURA_WIDGET_PROVISIONING_PROFILE" --identity "$SIGNING_IDENTITY")"
    cp "$AURA_HOST_PROVISIONING_PROFILE" "$CONTENTS/embedded.provisionprofile"
    cp "$AURA_WIDGET_PROVISIONING_PROFILE" "$CONTENTS/PlugIns/AuraWidget.appex/Contents/embedded.provisionprofile"
    if [[ -n "$TEAM_IDENTIFIER" && "${AURA_ENABLE_ICLOUD_SYNC:-0}" == "1" ]]; then
      /usr/libexec/PlistBuddy -c \
        "Set :com.apple.developer.ubiquity-kvstore-identifier $TEAM_IDENTIFIER.fm.aura.Aura" \
        "$ENTITLEMENTS_FILE"
    else
      /usr/libexec/PlistBuddy -c "Delete :com.apple.developer.ubiquity-kvstore-identifier" "$ENTITLEMENTS_FILE" 2>/dev/null || true
    fi
    codesign --force --deep --options runtime --timestamp=none \
      --sign "$SIGNING_IDENTITY" "$CONTENTS/Frameworks/Sparkle.framework"
    codesign --force --options runtime --timestamp=none \
      --entitlements "$ROOT/WidgetExtension/AuraWidget.entitlements" \
      --sign "$SIGNING_IDENTITY" "$CONTENTS/PlugIns/AuraWidget.appex"
    codesign --force --options runtime --timestamp=none \
      --entitlements "$ENTITLEMENTS_FILE" \
      --sign "$SIGNING_IDENTITY" "$APP"
    codesign --verify --deep --strict --verbose=2 "$APP"
    ACTUAL_TEAM="$(codesign -dv "$APP" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
    python3 "$ROOT/scripts/verify-widget-profiles.py" "$AURA_HOST_PROVISIONING_PROFILE" "$AURA_WIDGET_PROVISIONING_PROFILE" --app "$APP" --team "$ACTUAL_TEAM"
    echo "Signed with $SIGNING_IDENTITY"
  fi
  rm -f "$ENTITLEMENTS_FILE"
  trap - EXIT
fi

echo "Created $APP"
