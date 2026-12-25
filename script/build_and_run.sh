#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-run}"
APP_NAME="PaperCut"
BUNDLE_ID="local.papercut.macos"
MIN_SYSTEM_VERSION="26.0"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
APP_CONTENTS="$APP_BUNDLE/Contents"
APP_MACOS="$APP_CONTENTS/MacOS"
APP_RESOURCES="$APP_CONTENTS/Resources"
APP_BINARY="$APP_MACOS/$APP_NAME"
INFO_PLIST="$APP_CONTENTS/Info.plist"

if [[ "$MODE" == "--test" || "$MODE" == "test" ]]; then
  CLT_FW="/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
  CLT_LIB="/Library/Developer/CommandLineTools/Library/Developer/usr/lib"
  if [[ -d "$CLT_FW/Testing.framework" ]]; then
    exec swift test \
      -Xswiftc -F -Xswiftc "$CLT_FW" \
      -Xlinker -F -Xlinker "$CLT_FW" \
      -Xlinker -rpath -Xlinker "$CLT_FW" \
      -Xlinker -rpath -Xlinker "$CLT_LIB"
  else
    exec swift test
  fi
fi

if [[ "$MODE" != "--build-only" && "$MODE" != "build" ]]; then
  pkill -x "$APP_NAME" >/dev/null 2>&1 || true
fi

if [[ "$MODE" == "--install" || "$MODE" == "install" || "$MODE" == "--release" || "$MODE" == "release" ]]; then
  swift build -c release --product "$APP_NAME"
  BUILD_BINARY="$(swift build -c release --show-bin-path)/$APP_NAME"
else
  swift build --product "$APP_NAME"
  BUILD_BINARY="$(swift build --show-bin-path)/$APP_NAME"
fi

rm -rf "$APP_BUNDLE"
mkdir -p "$APP_MACOS" "$APP_RESOURCES"
cp "$BUILD_BINARY" "$APP_BINARY"
chmod +x "$APP_BINARY"

if [[ -f "$ROOT_DIR/Assets/AppIcon.icns" ]]; then
  cp "$ROOT_DIR/Assets/AppIcon.icns" "$APP_RESOURCES/AppIcon.icns"
fi

for asset_img in "$ROOT_DIR"/Assets/EmptyRecentProjects*.* "$ROOT_DIR"/Assets/EmptyState*.* "$ROOT_DIR"/Assets/empty_recent_projects*.*; do
  if [[ -f "$asset_img" ]]; then
    cp "$asset_img" "$APP_RESOURCES/"
  fi
done

cat >"$INFO_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key>
  <string>$APP_NAME</string>
  <key>CFBundleIdentifier</key>
  <string>$BUNDLE_ID</string>
  <key>CFBundleName</key>
  <string>PaperCut</string>
  <key>CFBundleDisplayName</key>
  <string>PaperCut · 纸剪</string>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleLocalizations</key>
  <array>
    <string>zh_CN</string>
  </array>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIconName</key>
  <string>AppIcon</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>LSMinimumSystemVersion</key>
  <string>$MIN_SYSTEM_VERSION</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
  <key>NSSpeechRecognitionUsageDescription</key>
  <string>PaperCut 使用 macOS 本地离线语音引擎将口播音视频转写为逐字稿，音频不会上传云端。</string>
  <key>NSMicrophoneUsageDescription</key>
  <string>PaperCut 仅分析您导入的本地音视频文件。</string>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key>
      <string>Media File</string>
      <key>CFBundleTypeRole</key>
      <string>Viewer</string>
      <key>LSHandlerRank</key>
      <string>Alternate</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>public.movie</string>
        <string>public.audio</string>
      </array>
    </dict>
  </array>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$APP_BUNDLE" >/dev/null 2>&1 || true

open_app() {
  /usr/bin/open -n "$APP_BUNDLE"
}

case "$MODE" in
  run)
    open_app
    ;;
  --build-only|build)
    echo "Built bundle: $APP_BUNDLE"
    ;;
  --debug|debug)
    lldb -- "$APP_BINARY"
    ;;
  --logs|logs)
    open_app
    /usr/bin/log stream --info --style compact --predicate "process == \"$APP_NAME\""
    ;;
  --telemetry|telemetry)
    open_app
    /usr/bin/log stream --info --style compact --predicate "subsystem == \"$BUNDLE_ID\""
    ;;
  --install|install)
    if [[ -d "/Volumes/Apps" ]]; then
      DEST_APP="/Volumes/Apps/$APP_NAME.app"
      rm -rf "$DEST_APP"
      cp -R "$APP_BUNDLE" "$DEST_APP"
      codesign --force --deep --sign - "$DEST_APP" >/dev/null 2>&1 || true
      ln -sfn "$DEST_APP" "/Applications/$APP_NAME.app"
      rm -rf "$DIST_DIR"
      echo "Installed Release app to $DEST_APP and symlinked /Applications/$APP_NAME.app"
      /usr/bin/open "/Applications/$APP_NAME.app"
    else
      DEST_APP="/Applications/$APP_NAME.app"
      rm -rf "$DEST_APP"
      cp -R "$APP_BUNDLE" "$DEST_APP"
      codesign --force --deep --sign - "$DEST_APP" >/dev/null 2>&1 || true
      rm -rf "$DIST_DIR"
      echo "Installed Release app to $DEST_APP"
      /usr/bin/open "$DEST_APP"
    fi
    ;;
  --verify|verify)
    open_app
    sleep 1.5
    pgrep -x "$APP_NAME" >/dev/null
    echo "Verified $APP_NAME is running (PID: $(pgrep -x "$APP_NAME" | tr '\n' ' '))"
    ;;
  *)
    echo "usage: $0 [run|--build-only|--debug|--logs|--telemetry|--verify]" >&2
    exit 2
    ;;
esac
