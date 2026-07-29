#!/bin/bash
set -e

# 切到脚本所在目录
cd "$(dirname "$0")"

APP_NAME="CopyBoard"
BUILD_DIR="build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
EXE="$APP_BUNDLE/Contents/MacOS/$APP_NAME"

echo "==> 编译 $APP_NAME"
swiftc Sources/main.swift \
  -O \
  -framework Cocoa \
  -framework Carbon \
  -framework Vision \
  -o "$BUILD_DIR/$APP_NAME"

echo "==> 打包为 .app"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mv "$BUILD_DIR/$APP_NAME" "$EXE"

cat > "$APP_BUNDLE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundleDisplayName</key>
    <string>$APP_NAME</string>
    <key>CFBundleIdentifier</key>
    <string>com.copyboard.app</string>
    <key>CFBundleVersion</key>
    <string>1.0</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleExecutable</key>
    <string>$APP_NAME</string>
    <key>LSMinimumSystemVersion</key>
    <string>11.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>LSUIElement</key>
    <true/>
</dict>
</plist>
PLIST

echo "==> 完成：$APP_BUNDLE"
echo "    运行：open build/$APP_NAME.app"
