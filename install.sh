#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_SRC="${SCRIPT_DIR}/cloudflare-tunnel"
DATA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/noctalia/plugins"
DEST="${DATA_DIR}/cloudflare-tunnel"

mkdir -p "$DATA_DIR"
if [[ -e "$DEST" && ! -L "$DEST" ]]; then
  echo "Refusing to replace non-symlink directory: $DEST" >&2
  exit 1
fi
ln -sfn "$PLUGIN_SRC" "$DEST"
echo "Linked: $DEST -> $PLUGIN_SRC"

if command -v noctalia >/dev/null 2>&1; then
  noctalia plugins lint "$PLUGIN_SRC"
  echo "Enable with: noctalia msg plugins enable aayushsigdel/cloudflare-tunnel"
  echo "Open panel:  noctalia msg panel-toggle aayushsigdel/cloudflare-tunnel:panel"
fi
