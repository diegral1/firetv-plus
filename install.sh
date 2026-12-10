#!/usr/bin/env bash
# FireTV+ one-command installer:
#
#   curl -fsSL https://raw.githubusercontent.com/diegraldev/firetv-plus/main/install.sh | bash
#
# Clones (or updates) the repo to ~/.firetv-plus and launches the
# interactive wizard. Safe to re-run: an existing clone is fast-forwarded.
set -euo pipefail

REPO_URL="${FIRETV_PLUS_REPO:-https://github.com/diegraldev/firetv-plus.git}"
DEST="${FIRETV_PLUS_HOME:-$HOME/.firetv-plus}"

if ! command -v git >/dev/null 2>&1; then
  echo "ERROR: git is required. Install it first (e.g. sudo apt install git / brew install git)." >&2
  exit 1
fi

if [ -d "$DEST/.git" ]; then
  echo "FireTV+ already installed at $DEST — updating..."
  git -C "$DEST" pull --ff-only
elif [ -e "$DEST" ]; then
  echo "ERROR: $DEST exists but is not a FireTV+ clone. Remove it or set FIRETV_PLUS_HOME." >&2
  exit 1
else
  echo "Cloning FireTV+ to $DEST ..."
  git clone --depth 1 "$REPO_URL" "$DEST"
fi

chmod +x "$DEST/firetv-plus.sh" 2>/dev/null || true
echo "Launching the FireTV+ wizard (Ctrl-C to exit; backups land in $DEST/backups/)..."
exec bash "$DEST/firetv-plus.sh" "$@"
