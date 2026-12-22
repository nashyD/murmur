#!/bin/bash
# Installs the freshly built Murmur.app into /Applications and starts it.
#
#   ./scripts/install.sh            install and start
#   ./scripts/install.sh --login    also start Murmur at every login
#
# The order matters. Murmur is asked to quit and given time to do it, because
# killing it mid-write is how a half-copied bundle ends up running. The copy
# goes over the existing bundle in place with ditto, so there is never a second
# Murmur.app for LaunchServices to pick the wrong one from.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT/build.noindex/Murmur.app"
DEST="/Applications/Murmur.app"
LABEL="com.nashdavis.murmur"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
DOMAIN="gui/$(id -u)"
LOGIN=0
[ "${1:-}" = "--login" ] && LOGIN=1

if [ ! -x "$SRC/Contents/MacOS/Murmur" ]; then
  echo "No build found. Run ./build.sh first."
  exit 1
fi

requirement() {
  codesign -d -r- "$1" 2>&1 | sed -n 's/^designated => //p'
}

# Replacing an identity-signed app with an ad-hoc one changes what macOS thinks
# the app is, and the Accessibility and Microphone grants go with it.
if [ -d "$DEST" ]; then
  if requirement "$DEST" | grep -q "certificate leaf" \
     && ! requirement "$SRC" | grep -q "certificate leaf"; then
    echo "The installed Murmur is signed with a local identity and this build is ad-hoc."
    echo "Installing it would drop Murmur's permissions. Sign the build first:"
    echo "  ./scripts/make-signing-identity.sh   (once)"
    echo "  ./build.sh"
    exit 1
  fi
fi

echo "==> Asking Murmur to quit"
osascript -e 'quit app "Murmur"' >/dev/null 2>&1 || true
for _ in $(seq 1 50); do
  pgrep -x Murmur >/dev/null || break
  sleep 0.2
done
if pgrep -x Murmur >/dev/null; then
  echo "Murmur is still running. Quit it from its menu and run this again."
  exit 1
fi

echo "==> Copying to $DEST"
ditto "$SRC" "$DEST"

if [ "$LOGIN" = 1 ] && [ ! -f "$PLIST" ]; then
  echo "==> Adding the login item"
  mkdir -p "$(dirname "$PLIST")" "$HOME/Library/Logs"
  cat > "$PLIST" <<PLIST_END
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LABEL</string>
    <key>Program</key>
    <string>$DEST/Contents/MacOS/Murmur</string>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <dict>
        <key>SuccessfulExit</key>
        <false/>
    </dict>
    <key>ThrottleInterval</key>
    <integer>10</integer>
    <key>ProcessType</key>
    <string>Interactive</string>
    <key>StandardOutPath</key>
    <string>$HOME/Library/Logs/Murmur.log</string>
    <key>StandardErrorPath</key>
    <string>$HOME/Library/Logs/Murmur.log</string>
</dict>
</plist>
PLIST_END
fi

echo "==> Starting Murmur"
loaded() { launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; }
if [ "$LOGIN" = 1 ]; then
  # Asked for by name, so a login item that was switched off is switched on.
  launchctl enable "$DOMAIN/$LABEL" 2>/dev/null || true
  loaded || launchctl bootstrap "$DOMAIN" "$PLIST"
  launchctl kickstart "$DOMAIN/$LABEL"
elif loaded; then
  # launchd already owns the process, so it is the one to start it.
  launchctl kickstart "$DOMAIN/$LABEL"
else
  # No login item, or one that somebody turned off. Leave that as it is.
  open "$DEST"
fi

echo "Murmur is installed. Look for the microphone in the menu bar."
