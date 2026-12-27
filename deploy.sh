#!/bin/bash
# Build TV Lights (build.sh) and install it on $HELPER_HOST as a LaunchAgent in $HELPER_USER's desktop
# session (settings in local/local.env). Use this for the first install and for LaunchAgent changes;
# ship ordinary updates with ./release.sh.
# Usage: ./deploy.sh      (the token from $TOKEN_FILE is written to config.json on first install only)
set -euo pipefail
cd "$(dirname "$0")"
[ -f local/local.env ] || { echo "copy local.env.example to local/local.env and fill it in"; exit 1; }
source local/local.env
HOST=$HELPER_HOST
APP_USER=$HELPER_USER
LABEL=$BUNDLE_ID
DEST="/Users/$APP_USER/Library/Application Support/music-sync"

./build.sh
REMOTE_TMP=$(ssh "$HOST" mktemp -d /tmp/music-sync.XXXXXX)   # /tmp so the home user can read it
trap 'ssh "$HOST" rm -rf "$REMOTE_TMP"' EXIT

tar -C dist -cf - "TV Lights.app" | ssh "$HOST" "tar -C $REMOTE_TMP -xf -"
sed -e "s|@BUNDLE_ID@|$LABEL|g" -e "s|@HOME@|/Users/$APP_USER|g" helper/LaunchAgent.plist | ssh "$HOST" "cat > $REMOTE_TMP/agent.plist"
ssh "$HOST" "chmod -R go+rX $REMOTE_TMP"   # the app and plist aren't secret; the home user must read them

UIDN=$(ssh "$HOST" id -u "$APP_USER")
ssh "$HOST" sudo launchctl bootout "gui/$UIDN/$LABEL" 2>/dev/null || true
# File operations in the home user's folders run as that user, never as root.
ssh "$HOST" sudo -u "$APP_USER" bash -s -- "$REMOTE_TMP" "$APP_USER" "$LABEL" <<'REMOTE'
set -euo pipefail
SRC=$1; HOME="/Users/$2"; LABEL=$3
DEST="$HOME/Library/Application Support/music-sync"
mkdir -p -m 700 "$DEST"
mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"
# Copy first, then swap, so a failed copy leaves the installed app in place.
rm -rf "$HOME/Applications/.TV Lights.app.new"
ditto "$SRC/TV Lights.app" "$HOME/Applications/.TV Lights.app.new"
rm -rf "$HOME/Applications/TV Lights.app" "$DEST/music-sync"
mv "$HOME/Applications/.TV Lights.app.new" "$HOME/Applications/TV Lights.app"
cp "$SRC/agent.plist" "$HOME/Library/LaunchAgents/$LABEL.plist"
chmod 644 "$HOME/Library/LaunchAgents/$LABEL.plist"
REMOTE

if [ -n "$TOKEN_FILE" ] && ! ssh "$HOST" sudo -u "$APP_USER" test -f "\"$DEST/config.json\""; then
  python3 - "$TOKEN_FILE" helper/config.example.json <<'PY' | ssh "$HOST" "sudo -u $APP_USER bash -c 'umask 077; cat > \"$DEST/config.json\"'"
import json,sys
c=json.load(open(sys.argv[2])); c["token"]=open(sys.argv[1]).read().strip(); print(json.dumps(c,indent=2))
PY
  echo "config.json created"
fi
ssh "$HOST" sudo launchctl bootstrap "gui/$UIDN" "/Users/$APP_USER/Library/LaunchAgents/$LABEL.plist"
sleep 4
ssh "$HOST" sudo tail -4 "/Users/$APP_USER/Library/Logs/music-sync.log"
