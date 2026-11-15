#!/bin/zsh
set -euo pipefail

ROOT_DIR=${0:A:h:h}
"$ROOT_DIR/scripts/build-app.sh"
INSTALL_DIR="$HOME/Applications"
mkdir -p "$INSTALL_DIR"
ditto "$ROOT_DIR/dist/OpenFlow.app" "$INSTALL_DIR/OpenFlow.app"
echo "Installed $INSTALL_DIR/OpenFlow.app"
echo "Launch it with: open '$INSTALL_DIR/OpenFlow.app'"

