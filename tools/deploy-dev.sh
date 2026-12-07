#!/usr/bin/env bash
# Copies src/RoomEQ into the manual Lyrion plugin folder on the server (without sudo) and restarts Lyrion.
# One-time setup on the server (as a user with sudo): the folder must belong to the ssh user:
#   sudo install -d -o audio /var/lib/squeezeboxserver/Plugins/RoomEQ
# Usage: tools/deploy-dev.sh [--no-restart]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST=/var/lib/squeezeboxserver/Plugins/RoomEQ

ssh -o BatchMode=yes lyrion "test -w '$DEST' || { echo 'not writable: $DEST (see the setup line in tools/deploy-dev.sh)' >&2; exit 1; }"
ssh -o BatchMode=yes lyrion "find '$DEST' -mindepth 1 -delete"
scp -q -r "$ROOT"/src/RoomEQ/. "lyrion:$DEST/"
ssh -o BatchMode=yes lyrion "cd '$DEST' && find . -type d -exec chmod 755 {} + && find . -type f -exec chmod 644 {} +"
echo "deploy ok: $DEST"

if [ "${1:-}" != "--no-restart" ]; then
    bash "$ROOT/../CD-plugin/tools/lms-restart.sh"
fi
