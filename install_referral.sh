#!/bin/bash
# Runs referral.rb (long polling) as a LaunchAgent that restarts it if it ever exits.
# Uninstall: launchctl bootout gui/$(id -u)/com.usnews.referral && rm ~/Library/LaunchAgents/com.usnews.referral.plist
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
PLIST="$HOME/Library/LaunchAgents/com.usnews.referral.plist"
mkdir -p "$HOME/Library/LaunchAgents" "$DIR/logs"
cat > "$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.usnews.referral</string>
  <key>ProgramArguments</key><array><string>/usr/bin/ruby</string><string>$DIR/referral.rb</string><string>run</string></array>
  <key>WorkingDirectory</key><string>$DIR</string>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>15</integer>
  <key>StandardOutPath</key><string>$DIR/logs/referral.log</string>
  <key>StandardErrorPath</key><string>$DIR/logs/referral.log</string>
</dict></plist>
PL
launchctl bootout "gui/$(id -u)/com.usnews.referral" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "Referral bot running. Log: $DIR/logs/referral.log"
