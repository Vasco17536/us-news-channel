#!/bin/bash
# One tick from this Mac, sharing posting history with GitHub Actions through the `state` branch:
# pull the latest history, post if due, push the history back. Whichever runner ticks first posts;
# the other sees the fresh history and waits, so stories never go out twice.
set -uo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$DIR" || exit 1
export GIT_SSH_COMMAND="ssh -i $HOME/.ssh/usnews_github -o IdentitiesOnly=yes -o ConnectTimeout=15"
REMOTE=git@github.com:Vasco17536/us-news-channel.git
# the extra channels' configs carry no token: reuse the one in the local (gitignored) config.json
[ -z "${TELEGRAM_BOT_TOKEN:-}" ] && export TELEGRAM_BOT_TOKEN=$(/usr/bin/ruby -rjson -e 'print JSON.parse(File.read("config.json"))["bot_token"].to_s')

if git fetch -q --depth=1 "$REMOTE" state 2>/dev/null; then
  for f in $(git ls-tree --name-only FETCH_HEAD); do git show "FETCH_HEAD:$f" > "$f"; done
else
  echo "[$(date '+%F %T')] could not fetch history from GitHub, skipping this tick"
  exit 0 # never post with stale history: that is how duplicates happen
fi
before=$(cat state*.json | shasum)

if [ $# -gt 0 ]; then
  # one-off command with the shared history, e.g.: BOT_CONFIG=channels/china.json ./mac_tick.sh article post.html
  /usr/bin/ruby usnews.rb "$@"
else
  # paused: /usr/bin/ruby usnews.rb tick
  # paused: [ -f "$DIR/channels/.enabled" ] && BOT_CONFIG=channels/games.json /usr/bin/ruby usnews.rb tick
  # paused: [ -f "$DIR/channels/.enabled" ] && BOT_CONFIG=channels/funny.json /usr/bin/ruby funnyvids.rb tick
  # paused: [ -f "$DIR/channels/.enabled" ] && BOT_CONFIG=channels/defense.json /usr/bin/ruby usnews.rb tick
  [ -f "$DIR/channels/.enabled" ] && BOT_CONFIG=channels/defense-ru.json /usr/bin/ruby usnews.rb tick
  [ -f "$DIR/channels/.enabled" ] && BOT_CONFIG=channels/china.json /usr/bin/ruby usnews.rb tick
fi

[ "$(cat state*.json | shasum)" = "$before" ] && exit 0
TMP=$(mktemp -d)
cp state*.json "$TMP/"
(cd "$TMP" && git init -q -b state && git add -f state*.json &&
  git -c user.name=usnews-bot -c user.email=usnews@users.noreply.github.com commit -qm "posting history (mac)" &&
  git push -qf "$REMOTE" state) || echo "[$(date '+%F %T')] could not push history"
rm -rf "$TMP"
