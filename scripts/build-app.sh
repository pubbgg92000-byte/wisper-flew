#!/bin/zsh
set -euo pipefail

ROOT_DIR=${0:A:h:h}
APP_DIR="$ROOT_DIR/dist/OpenFlow.app"
BIN_DIR="$APP_DIR/Contents/MacOS"

cd "$ROOT_DIR"
swift build -c release
mkdir -p "$BIN_DIR"
cp ".build/release/OpenFlow" "$BIN_DIR/OpenFlow"
cp "resources/Info.plist" "$APP_DIR/Contents/Info.plist"
codesign --force --deep --sign - "$APP_DIR"
echo "Built $APP_DIR"

