#!/bin/bash
# Installs a macOS LaunchAgent that runs `usnews.rb tick` every 15 minutes (at :00, :15, :30, :45).
# Uninstall: launchctl bootout gui/$(id -u)/com.usnews.channel && rm ~/Library/LaunchAgents/com.usnews.channel.plist
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
PLIST="$HOME/Library/LaunchAgents/com.usnews.channel.plist"
[ -f "$DIR/config.json" ] || { echo "Create config.json first (cp config.example.json config.json, add bot_token + channel)"; exit 1; }
mkdir -p "$HOME/Library/LaunchAgents" "$DIR/logs"

INTERVALS=""
for h in $(seq 0 23); do for m in 0 15 30 45; do
  INTERVALS+="<dict><key>Hour</key><integer>$h</integer><key>Minute</key><integer>$m</integer></dict>"
done; done

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.usnews.channel</string>
  <key>ProgramArguments</key><array><string>/usr/bin/ruby</string><string>$DIR/usnews.rb</string><string>tick</string></array>
  <key>WorkingDirectory</key><string>$DIR</string>
  <key>StartCalendarInterval</key><array>$INTERVALS</array>
  <key>StandardOutPath</key><string>$DIR/logs/bot.log</string>
  <key>StandardErrorPath</key><string>$DIR/logs/bot.log</string>
</dict></plist>
EOF

launchctl bootout "gui/$(id -u)/com.usnews.channel" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "Installed. Posts every 15 min while this Mac is awake. Log: $DIR/logs/bot.log"
