#!/bin/zsh
set -euo pipefail

ROOT_DIR=${0:A:h:h}
APP_DIR="$ROOT_DIR/dist/OpenFlow.app"
BIN_DIR="$APP_DIR/Contents/MacOS"
BUNDLE_ID="dev.openflow.mac"
LOCAL_IDENTITY_NAME="OpenFlow Local Code Signing"

cd "$ROOT_DIR"
swift build -c release
rm -rf "$APP_DIR"
mkdir -p "$BIN_DIR"
cp ".build/release/OpenFlow" "$BIN_DIR/OpenFlow"
cp "resources/Info.plist" "$APP_DIR/Contents/Info.plist"

# Pick a *stable* signing identity so macOS keeps Accessibility / Input Monitoring /
# Keychain grants across rebuilds. Ad-hoc signatures change on every build, which makes
# macOS treat each build as a new app.
#   1. $OPENFLOW_SIGN_IDENTITY (name or SHA-1), if set
#   2. a self-signed "OpenFlow Local Code Signing" identity (see scripts/create-signing-identity.sh)
#   3. the first "Apple Development" / "Developer ID Application" identity in your keychain
#   4. ad-hoc (works, but permissions must be re-granted after each rebuild)
pick_identity() {
  if [[ -n "${OPENFLOW_SIGN_IDENTITY:-}" ]]; then
    echo "$OPENFLOW_SIGN_IDENTITY"; return
  fi
  local all valid
  all=$(security find-identity -p codesigning 2>/dev/null || true)
  valid=$(security find-identity -v -p codesigning 2>/dev/null || true)
  local hash
  hash=$(echo "$all" | awk -v n="\"$LOCAL_IDENTITY_NAME\"" 'index($0, n) { print $2; exit }')
  if [[ -n "$hash" ]]; then echo "$hash"; return; fi
  hash=$(echo "$valid" | awk '/"Developer ID Application:|"Apple Development:/ { print $2; exit }')
  if [[ -n "$hash" ]]; then echo "$hash"; return; fi
  echo "-"
}

IDENTITY=$(pick_identity)
if [[ "$IDENTITY" == "-" ]]; then
  echo "warning: no stable code-signing identity found; signing ad-hoc."
  echo "         macOS will forget OpenFlow's permissions after every rebuild."
  echo "         Run ./scripts/create-signing-identity.sh once to fix this."
  codesign --force --sign - --identifier "$BUNDLE_ID" "$APP_DIR"
else
  NAME=$(security find-identity -p codesigning 2>/dev/null | awk -v h="$IDENTITY" '$2 == h { $1=""; $2=""; sub(/^  /, ""); print; exit }')
  echo "Signing with ${NAME:-$IDENTITY}"
  codesign --force --sign "$IDENTITY" --identifier "$BUNDLE_ID" --timestamp=none "$APP_DIR"
fi
codesign --verify --strict "$APP_DIR"
echo "Built $APP_DIR"
