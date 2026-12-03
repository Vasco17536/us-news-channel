#!/bin/bash
# Deploys the bot to an Ubuntu/Debian VPS and runs it every 15 minutes via cron.
#   ./deploy_vps.sh <server-ip>            # first deploy or update (root login with ~/.ssh/usnews_vps)
#   ./deploy_vps.sh <server-ip> --logs     # show the last 30 log lines from the server
# After a successful first deploy it stops the Mac LaunchAgent, so posts never go out twice.
set -euo pipefail
HOST="${1:?usage: ./deploy_vps.sh <server-ip> [--logs]}"
KEY="$HOME/.ssh/usnews_vps"
DIR="$(cd "$(dirname "$0")" && pwd)"
SSH=(ssh -i "$KEY" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 "root@$HOST")
APP=/opt/usnews

if [ "${2:-}" = "--logs" ]; then "${SSH[@]}" "tail -n 30 $APP/logs/bot.log"; exit 0; fi
[ -f "$DIR/config.json" ] || { echo "config.json missing"; exit 1; }

echo "1/5 Preparing server (ruby, cron, app user)…"
"${SSH[@]}" 'export DEBIAN_FRONTEND=noninteractive
  command -v ruby >/dev/null || { apt-get update -qq && apt-get install -y -qq ruby cron >/dev/null; }
  id usnews >/dev/null 2>&1 || useradd --system --create-home --shell /usr/sbin/nologin usnews
  mkdir -p '"$APP"'/logs && chown -R usnews:usnews '"$APP"'
  systemctl enable --now cron >/dev/null 2>&1 || true
  ruby -v'

PLIST="$HOME/Library/LaunchAgents/com.usnews.channel.plist"
trap '[ -f "$PLIST" ] && launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null; echo "Deploy failed: Mac autoposting restored."' ERR
echo "2/5 Pausing Mac autoposting during the move…"
launchctl bootout "gui/$(id -u)/com.usnews.channel" 2>/dev/null || true

echo "3/5 Copying bot, config and posting history…"
tar -C "$DIR" -czf - usnews.rb config.json $( [ -f "$DIR/state.json" ] && echo state.json ) assets \
  | "${SSH[@]}" "tar -C $APP -xzf - && chown -R usnews:usnews $APP && chmod 600 $APP/config.json"

echo "4/5 Installing cron job (every 15 min) and log rotation…"
"${SSH[@]}" "cat > /etc/cron.d/usnews <<'EOF'
SHELL=/bin/bash
*/15 * * * * usnews cd $APP && /usr/bin/ruby usnews.rb tick >> logs/bot.log 2>&1
EOF
chmod 644 /etc/cron.d/usnews
cat > /etc/logrotate.d/usnews <<'EOF'
$APP/logs/bot.log {
  weekly
  rotate 4
  compress
  missingok
  notifempty
  copytruncate
}
EOF"

echo "5/5 Test: checking Telegram access from the server…"
"${SSH[@]}" "cd $APP && runuser -u usnews -- /usr/bin/ruby usnews.rb check && runuser -u usnews -- /usr/bin/ruby usnews.rb top 3"

trap - ERR
rm -f "$PLIST"
echo "Done. The server now posts every 15 min; Mac autoposting is off."
echo "Logs:  ./deploy_vps.sh $HOST --logs"
