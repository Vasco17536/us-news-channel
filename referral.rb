#!/usr/bin/ruby
# encoding: utf-8
# Referral contest bot — stdlib only, long polling. Every user gets a personal invite link per
# channel (createChatInviteLink); Telegram tells us who joined through which link (chat_member
# updates), so only real joins count, and anyone who leaves again is taken off the inviter's score.
#
#   ruby referral.rb run         # serve forever (LaunchAgent com.usnews.referral)
#   ruby referral.rb announce    # post the contest invitation in every channel
#   ruby referral.rb leaderboard # post this week's top inviters in every channel
#   ruby referral.rb setup       # bot name, description, command menu

Encoding.default_external = Encoding::UTF_8
require 'net/http'
require 'uri'
require 'json'
require 'cgi'

DIR = File.expand_path(__dir__)
ENV['TZ'] = 'America/New_York'
TOKEN = (ENV['TELEGRAM_BOT_TOKEN'].to_s.strip.empty? ? JSON.parse(File.read(File.join(DIR, 'config.json')))['bot_token'] : ENV['TELEGRAM_BOT_TOKEN']).to_s.strip
STATE_FILE = File.join(DIR, 'referrals.json')
ANNOUNCED_FILE = File.join(DIR, 'referrals.announced')
CHANNELS = [
  { 'id' => '@usnewsnow15', 'title' => 'US News Now', 'emoji' => '🇺🇸', 'pitch' => 'top US news every 5 minutes' },
  { 'id' => '@gamingnewsfeed', 'title' => 'Gaming News Now', 'emoji' => '🎮', 'pitch' => 'the biggest gaming news every 30 minutes' },
  { 'id' => '@funnyvideoshourly', 'title' => 'Funny Videos Daily', 'emoji' => '😂', 'pitch' => 'a funny video every hour' },
  { 'id' => '@defensetechwire', 'title' => 'Defense Tech Wire', 'emoji' => '🛡', 'pitch' => 'global defense tech & strategy every 30 minutes' },
  { 'id' => '@voentech_news', 'title' => 'Военные технологии', 'emoji' => '🇷🇺', 'pitch' => 'мировая оборонка на русском каждые 30 минут' }
].freeze
LEADERBOARD_WDAY = 0  # Sunday
LEADERBOARD_HOUR = 12 # noon ET

def log(msg)
  puts "[#{Time.now.strftime('%Y-%m-%d %H:%M:%S %Z')}] #{msg}"
  $stdout.flush
end

def esc(s)
  CGI.escapeHTML(s.to_s)
end

def tg(method, params = {}, read_timeout = 20)
  uri = URI("https://api.telegram.org/bot#{TOKEN}/#{method}")
  res = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 10, read_timeout: read_timeout) do |h|
    h.post(uri.path, params.to_json, 'Content-Type' => 'application/json')
  end
  body = JSON.parse(res.body)
  return body['result'] if body['ok']
  if (wait = body.dig('parameters', 'retry_after'))
    sleep wait + 1
    return tg(method, params, read_timeout)
  end
  raise "Telegram #{method} failed: #{body['description']}"
end

# ---------- state ----------
# users:  { uid => { name, links: { chan_idx => url } } }
# links:  { url => [uid, chan_idx] }
# joins:  [ { inviter, user, chan, t } ]   (removed again if the user leaves)
def load_state
  s = File.exist?(STATE_FILE) ? JSON.parse(File.read(STATE_FILE)) : {}
  s['offset'] ||= 0
  s['users'] ||= {}
  s['links'] ||= {}
  s['joins'] ||= []
  s
end

def save_state(s)
  File.write(STATE_FILE + '.tmp', JSON.pretty_generate(s))
  File.rename(STATE_FILE + '.tmp', STATE_FILE)
end

def week_start
  t = Time.now
  d = Time.local(t.year, t.month, t.day) - ((t.wday - LEADERBOARD_WDAY) % 7) * 86_400
  d + LEADERBOARD_HOUR * 3600 > t ? d - 7 * 86_400 + LEADERBOARD_HOUR * 3600 : d + LEADERBOARD_HOUR * 3600
end

def score(s, uid, since: 0)
  s['joins'].count { |j| j['inviter'] == uid && j['t'] >= since }
end

def ranking(s, since: 0)
  s['joins'].select { |j| j['t'] >= since }.group_by { |j| j['inviter'] }
            .map { |uid, js| [uid, js.size] }.sort_by { |uid, n| [-n, uid] }
end

def display_name(s, uid)
  n = s.dig('users', uid, 'name').to_s.strip
  n.empty? ? 'Anonymous' : n[0, 24]
end

# ---------- bot screens ----------
def share_url(link, text)
  "https://t.me/share/url?url=#{CGI.escape(link)}&text=#{CGI.escape(text)}"
end

def channel_picker
  { inline_keyboard: CHANNELS.each_with_index.map { |c, i| [{ text: "#{c['emoji']} #{c['title']}", callback_data: "pick:#{i}" }] } +
    [[{ text: '📊 My stats', callback_data: 'stats' }, { text: '🏆 Top inviters', callback_data: 'top' }]] }
end

def send_welcome(s, chat)
  text = "🎁 <b>Invite friends, climb the leaderboard</b>\n\n" \
         "Pick a channel and get your <b>personal invite link</b>. Every friend who joins through it counts for you.\n\n" \
         + CHANNELS.map { |c| "#{c['emoji']} <b>#{esc(c['title'])}</b> — #{esc(c['pitch'])}" }.join("\n") +
         "\n\n🏆 Every Sunday the top inviters of the week get a shout-out in all our channels.\n" \
         'Only real joins count: if someone leaves, they come off your score.'
  tg('sendMessage', chat_id: chat, text: text, parse_mode: 'HTML', reply_markup: channel_picker)
end

def link_for(s, uid, idx)
  s['users'][uid]['links'] ||= {}
  url = s['users'][uid]['links'][idx.to_s]
  return url if url
  c = CHANNELS[idx]
  url = tg('createChatInviteLink', chat_id: c['id'], name: "ref #{uid}"[0, 32])['invite_link']
  s['users'][uid]['links'][idx.to_s] = url
  s['links'][url] = [uid, idx]
  save_state(s)
  log "new link for #{uid} in #{c['id']}"
  url
end

def send_link(s, chat, uid, idx)
  c = CHANNELS[idx]
  url = link_for(s, uid, idx)
  n = s['joins'].count { |j| j['inviter'] == uid && j['chan'] == idx }
  text = "#{c['emoji']} <b>Your personal link to #{esc(c['title'])}</b>\n\n#{url}\n\n" \
         "Send it to friends or post it in your chats. Friends joined through it so far: <b>#{n}</b>.\n" \
         "I'll message you every time someone joins."
  tg('sendMessage', chat_id: chat, text: text, parse_mode: 'HTML', link_preview_options: { is_disabled: true },
                    reply_markup: { inline_keyboard: [[{ text: '📤 Share with friends', url: share_url(url, "#{c['emoji']} #{c['title']}: #{c['pitch']}. Join here:") }],
                                                      [{ text: '⬅️ Other channels', callback_data: 'menu' }, { text: '📊 My stats', callback_data: 'stats' }]] })
end

def send_stats(s, chat, uid)
  lines = CHANNELS.each_with_index.map do |c, i|
    "#{c['emoji']} #{esc(c['title'])}: <b>#{s['joins'].count { |j| j['inviter'] == uid && j['chan'] == i }}</b>"
  end
  week = ranking(s, since: week_start.to_i)
  rank = week.index { |u, _| u == uid }
  text = "📊 <b>Your invites</b>\n\n#{lines.join("\n")}\n\nTotal: <b>#{score(s, uid)}</b> · this week: <b>#{score(s, uid, since: week_start.to_i)}</b>\n" +
         (rank ? "Weekly rank: <b>##{rank + 1}</b> of #{week.size}" : 'Invite one friend to get on this week\'s leaderboard.')
  tg('sendMessage', chat_id: chat, text: text, parse_mode: 'HTML', reply_markup: channel_picker)
end

def top_text(s, since:, title:, n: 10)
  rows = ranking(s, since: since).first(n)
  return "#{title}\n\nNo invites yet. Be the first!" if rows.empty?
  medals = %w[🥇 🥈 🥉]
  "#{title}\n\n" + rows.each_with_index.map { |(uid, k), i| "#{medals[i] || "#{i + 1}."} #{esc(display_name(s, uid))} — <b>#{k}</b>" }.join("\n")
end

def send_top(s, chat)
  text = top_text(s, since: week_start.to_i, title: '🏆 <b>Top inviters this week</b>') + "\n\n" +
         top_text(s, since: 0, title: '⭐ <b>All time</b>', n: 5)
  tg('sendMessage', chat_id: chat, text: text, parse_mode: 'HTML', reply_markup: channel_picker)
end

# ---------- updates ----------
def remember_user(s, from)
  uid = from['id'].to_s
  s['users'][uid] ||= {}
  s['users'][uid]['name'] = [from['first_name'], from['last_name']].compact.join(' ')
  uid
end

def on_message(s, m)
  return unless m.dig('chat', 'type') == 'private' && m['from']
  uid = remember_user(s, m['from'])
  chat = m['chat']['id']
  case m['text'].to_s.strip
  when %r{\A/start(?:@\w+)?\s+c(\d)\z} then CHANNELS[$1.to_i] ? send_link(s, chat, uid, $1.to_i) : send_welcome(s, chat)
  when %r{\A/(start|help|menu)} then send_welcome(s, chat)
  when %r{\A/stats} then send_stats(s, chat, uid)
  when %r{\A/top} then send_top(s, chat)
  else send_welcome(s, chat)
  end
end

def on_callback(s, q)
  uid = remember_user(s, q['from'])
  chat = q.dig('message', 'chat', 'id') || q['from']['id']
  tg('answerCallbackQuery', callback_query_id: q['id']) rescue nil
  case q['data'].to_s
  when /\Apick:(\d)\z/ then send_link(s, chat, uid, $1.to_i) if CHANNELS[$1.to_i]
  when 'stats' then send_stats(s, chat, uid)
  when 'top' then send_top(s, chat)
  else send_welcome(s, chat)
  end
end

def on_chat_member(s, u)
  idx = CHANNELS.index { |c| c['id'].delete('@').casecmp?(u.dig('chat', 'username').to_s) }
  return unless idx
  user = u.dig('new_chat_member', 'user', 'id').to_s
  was = u.dig('old_chat_member', 'status')
  now = u.dig('new_chat_member', 'status')
  if %w[left kicked].include?(was) && now == 'member'
    inviter, = s['links'][u.dig('invite_link', 'invite_link')]
    return if inviter.nil? || inviter == user
    return if s['joins'].any? { |j| j['user'] == user && j['chan'] == idx } # counted once per channel
    s['joins'] << { 'inviter' => inviter, 'user' => user, 'chan' => idx, 't' => Time.now.to_i }
    save_state(s)
    log "join via #{inviter}'s link in #{CHANNELS[idx]['id']}"
    c = CHANNELS[idx]
    tg('sendMessage', chat_id: inviter.to_i, parse_mode: 'HTML',
                      text: "🎉 <b>+1!</b> A friend joined #{c['emoji']} #{esc(c['title'])} through your link.\n" \
                            "Total invites: <b>#{score(s, inviter)}</b> · this week: <b>#{score(s, inviter, since: week_start.to_i)}</b>") rescue log("notify failed: #{$!.message}")
  elsif was == 'member' && %w[left kicked].include?(now)
    before = s['joins'].size
    s['joins'].reject! { |j| j['user'] == user && j['chan'] == idx }
    save_state(s) if s['joins'].size != before
  end
end

# ---------- channel posts ----------
def bot_username
  @bot_username ||= tg('getMe')['username']
end

def announce
  CHANNELS.each_with_index do |c, i|
    text = "🎁 <b>Invite your friends to #{esc(c['title'])}</b>\n\n" \
           "Get your personal invite link from our bot. Every friend who joins through it counts for you, " \
           "and every Sunday we give the week's top inviters a shout-out here.\n\n" \
           "👇 Tap the button, it takes 5 seconds."
    msg = tg('sendMessage', chat_id: c['id'], text: text, parse_mode: 'HTML', disable_notification: true,
                            reply_markup: { inline_keyboard: [[{ text: '🔗 Get my invite link', url: "https://t.me/#{bot_username}?start=c#{i}" }]] })
    log "announced in #{c['id']} (msg #{msg['message_id']})"
  end
end

def post_leaderboard(s)
  since = week_start.to_i - 7 * 86_400
  rows = ranking(s, since: since).first(5)
  CHANNELS.each_with_index do |c, i|
    text = if rows.empty?
             "🏆 <b>Weekly invite leaderboard</b>\n\nNobody has invited a friend yet. The top spot is wide open!"
           else
             top_text(s, since: since, title: '🏆 <b>Top inviters of the week</b>', n: 5) + "\n\nThank you for sharing the channel! 🙌"
           end
    tg('sendMessage', chat_id: c['id'], text: text, parse_mode: 'HTML', disable_notification: true,
                      reply_markup: { inline_keyboard: [[{ text: '🔗 Get my invite link', url: "https://t.me/#{bot_username}?start=c#{i}" }]] })
  end
  log "leaderboard posted (#{rows.size} names)"
end

def setup
  tg('setMyName', name: 'Invite & Win 🎁') rescue log("name: #{$!.message}")
  tg('setMyShortDescription', short_description: 'Get your personal invite link to US News Now, Gaming News Now and Funny Videos Daily.') rescue log("short: #{$!.message}")
  tg('setMyDescription', description: "🎁 Invite friends to our channels and climb the weekly leaderboard.\n\n🇺🇸 US News Now\n🎮 Gaming News Now\n😂 Funny Videos Daily\n🛡 Defense Tech Wire\n🇷🇺 Военные технологии\n\nTap Start to get your personal link.") rescue log("desc: #{$!.message}")
  tg('setMyCommands', commands: [{ command: 'start', description: 'Get my invite links' }, { command: 'stats', description: 'My invites' }, { command: 'top', description: 'Top inviters' }])
  log "setup done for @#{bot_username}"
end

def run
  s = load_state
  s['last_board'] ||= Time.now.to_i # first leaderboard comes next Sunday, not at start-up
  log "referral bot running as @#{bot_username}"
  loop do
    begin
      if s['last_board'].to_i < week_start.to_i
        s['last_board'] = Time.now.to_i
        save_state(s)
        post_leaderboard(s) if File.exist?(ANNOUNCED_FILE) # set by `announce`, a separate process
      end
      ups = tg('getUpdates', { offset: s['offset'], timeout: 50, allowed_updates: %w[message callback_query chat_member] }, 70)
      ups.each do |u|
        s['offset'] = u['update_id'] + 1
        begin
          on_message(s, u['message']) if u['message']
          on_callback(s, u['callback_query']) if u['callback_query']
          on_chat_member(s, u['chat_member']) if u['chat_member']
        rescue StandardError => e
          log "update #{u['update_id']} failed: #{e.class}: #{e.message}"
        end
      end
      save_state(s) unless ups.empty?
    rescue StandardError => e
      log "poll error: #{e.class}: #{e.message}"
      sleep 5
    end
  end
end

case ARGV.first || 'run'
when 'run' then run
when 'setup' then setup
when 'announce'
  announce
  File.write(ANNOUNCED_FILE, Time.now.to_s)

when 'leaderboard' then post_leaderboard(load_state)
else abort 'usage: ruby referral.rb run|setup|announce|leaderboard'
end
