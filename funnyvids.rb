#!/usr/bin/ruby
# encoding: utf-8
# Funny video channel bot — stdlib only. Posts one YouTube video per hour as a link with the
# creator credited; Telegram plays YouTube links inline, so nothing is re-uploaded.
#
#   BOT_CONFIG=channels/funny.json ruby funnyvids.rb tick [--dry-run]  # post if the gap has passed
#   BOT_CONFIG=channels/funny.json ruby funnyvids.rb post [--dry-run]  # post the best unposted video now
#   BOT_CONFIG=channels/funny.json ruby funnyvids.rb top [N]           # show the ranking, posts nothing
#   BOT_CONFIG=channels/funny.json ruby funnyvids.rb setup|check

Encoding.default_external = Encoding::UTF_8
require 'net/http'
require 'uri'
require 'json'
require 'time'
require 'cgi'
require 'rexml/document'

DIR = File.expand_path(__dir__)
DRY = ARGV.include?('--dry-run')
CONFIG_PATH = ENV['BOT_CONFIG'].to_s.strip.empty? ? 'channels/funny.json' : ENV['BOT_CONFIG'].strip
CONFIG = JSON.parse(File.read(File.expand_path(CONFIG_PATH, DIR)))
NAME = File.basename(CONFIG_PATH, '.json')
STATE_FILE = File.join(DIR, DRY ? "state-#{NAME}.dryrun.json" : "state-#{NAME}.json")
ENV['TZ'] = CONFIG['timezone'] || 'America/New_York'
TOKEN = ENV['TELEGRAM_BOT_TOKEN'].to_s.strip
CHANNEL = CONFIG['channel']
HANDLE = CHANNEL.sub(/\A@/, '')
SKIP = Regexp.new(CONFIG['skip_regex'] || '\A\z', Regexp::IGNORECASE)

def log(msg)
  puts "[#{Time.now.strftime('%Y-%m-%d %H:%M:%S %Z')}] #{msg}"
  $stdout.flush
end

def esc(s)
  CGI.escapeHTML(s.to_s)
end

def load_state
  s = File.exist?(STATE_FILE) ? JSON.parse(File.read(STATE_FILE)) : {}
  s['posted'] ||= []
  s
end

def save_state(s)
  s['posted'].select! { |p| p['t'] > Time.now.to_i - 60 * 86_400 }
  File.write(STATE_FILE + '.tmp', JSON.pretty_generate(s))
  File.rename(STATE_FILE + '.tmp', STATE_FILE)
end

def http_get(url)
  uri = URI(url)
  Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 8, read_timeout: 12) do |h|
    res = h.request(Net::HTTP::Get.new(uri, 'User-Agent' => 'Mozilla/5.0 (compatible; FunnyVideosBot/1.0)'))
    raise "HTTP #{res.code}" unless res.is_a?(Net::HTTPSuccess)
    res.body.force_encoding('UTF-8').scrub('')
  end
end

# YouTube's public per-channel RSS: newest 15 uploads with view counts
def fetch_source(src)
  doc = REXML::Document.new(http_get("https://www.youtube.com/feeds/videos.xml?channel_id=#{src['id']}"))
  vids = []
  doc.elements.each('//entry') do |e|
    id = e.elements['yt:videoId']&.text
    title = e.elements['title']&.text.to_s.strip
    t = (Time.parse(e.elements['published']&.text.to_s) rescue nil)
    views = e.elements['media:group/media:community/media:statistics']&.attributes&.[]('views').to_i
    next if id.nil? || title.empty? || t.nil?
    title = CGI.unescapeHTML(title).gsub(/\s*#[[:alnum:]_]+/, '').strip # drop YouTube's "#shorts #fails" tails
    vids << { id: id, title: title, time: t, views: views, source: src } unless title.empty?
  end
  vids
end

def candidates(state)
  posted = state['posted'].map { |p| p['id'] }
  recent_sources = state['posted'].sort_by { |p| -p['t'] }.first(2).map { |p| p['source'] }
  max_age = (CONFIG['max_age_days'] || 7) * 86_400
  vids = CONFIG['sources'].map { |s| Thread.new { fetch_source(s) rescue (log("feed failed: #{s['name']}: #{$!.message}"); []) } }.flat_map(&:value)
  vids.select! { |v| Time.now - v[:time] < max_age && v[:title] !~ SKIP && !posted.include?(v[:id]) }
  vids.each do |v|
    age_h = [(Time.now - v[:time]) / 3600.0, 1].max
    # views per hour favours what is catching on right now; small bonus for brand-new uploads
    v[:score] = v[:views] / age_h + (age_h < 24 ? 500 : 0)
    v[:score] *= 0.3 if recent_sources.include?(v[:source]['name']) # vary the creators
  end
  vids.sort_by { |v| -v[:score] }
end

def share_url(text)
  "https://t.me/share/url?url=#{CGI.escape("https://t.me/#{HANDLE}")}&text=#{CGI.escape(text[0, 200])}"
end

def tg(method, params)
  if DRY
    log "DRY-RUN #{method}:\n#{params[:text] || params.to_json}\n#{'-' * 60}"
    return { 'message_id' => 0 }
  end
  raise 'No bot token: set TELEGRAM_BOT_TOKEN' if TOKEN.empty?
  res = Net::HTTP.post(URI("https://api.telegram.org/bot#{TOKEN}/#{method}"), params.to_json, 'Content-Type' => 'application/json')
  body = JSON.parse(res.body)
  unless body['ok']
    if (wait = body.dig('parameters', 'retry_after'))
      sleep wait + 1
      return tg(method, params)
    end
    raise "Telegram #{method} failed: #{body['description']}"
  end
  body['result']
end

def tags_for(v)
  tags = ['#FunnyVideos', v[:source]['tag']]
  tags << '#FunnyAnimals' if v[:title] =~ /\b(dog|dogs|puppy|cat|cats|kitten|pet|pets|goat|horse|parrot|bird|raccoon|bear)\b/i
  tags << '#Fails' if v[:title] =~ /\bfail\w*\b/i
  tags.compact.uniq.first(3).join(' ')
end

def post_video(state)
  v = candidates(state).first
  return log('no new videos to post') unless v
  url = "https://www.youtube.com/watch?v=#{v[:id]}"
  credit = %(<a href="https://www.youtube.com/channel/#{v[:source]['id']}">#{esc(v[:source]['name'])}</a>)
  text = "😂 <b>#{esc(v[:title])}</b>\n\n🎬 Video: #{credit} on YouTube\n#{tags_for(v)}\n\n" \
         "👉 <a href=\"https://t.me/#{HANDLE}\">@#{esc(HANDLE)}</a> — #{esc(CONFIG['tagline'] || 'a laugh every hour')}"
  markup = { inline_keyboard: [[{ text: '▶️ Watch on YouTube', url: url }, { text: '📤 Share', url: share_url("😂 #{v[:title]}") }]] }
  msg = tg('sendMessage', chat_id: CHANNEL, text: text, parse_mode: 'HTML', disable_notification: true, reply_markup: markup,
                          link_preview_options: { url: url, prefer_large_media: true, show_above_text: true })
  state['posted'] << { 't' => Time.now.to_i, 'id' => v[:id], 'source' => v[:source]['name'], 'title' => v[:title], 'msg_id' => msg['message_id'] }
  log "posted (#{v[:source]['name']}, #{v[:views]} views): #{v[:title]}"
end

def setup
  tg('setChatDescription', chat_id: CHANNEL, description: CONFIG['channel_description'].to_s[0, 255]) rescue log("description: #{$!.message}")
  text = CONFIG['welcome'].join("\n").gsub('{handle}', HANDLE)
  msg = tg('sendMessage', chat_id: CHANNEL, text: text, parse_mode: 'HTML', link_preview_options: { is_disabled: true },
                          reply_markup: { inline_keyboard: [[{ text: '📤 Share the channel', url: share_url('A funny video every hour 😂') }]] })
  tg('pinChatMessage', chat_id: CHANNEL, message_id: msg['message_id'], disable_notification: true)
  log 'setup done: description, pinned welcome post'
end

def check
  me = tg('getMe', {})
  m = tg('getChatMember', chat_id: CHANNEL, user_id: me['id'])
  log "bot @#{me['username']} in #{CHANNEL}: #{m['status']}, can_post=#{m['can_post_messages']}"
end

cmd = (ARGV - ['--dry-run']).first || 'tick'
lock = File.open(STATE_FILE.sub(/\.json\z/, '.lock'), File::CREAT | File::RDWR)
exit 0 unless lock.flock(File::LOCK_EX | File::LOCK_NB)
state = load_state
begin
  case cmd
  when 'tick'
    last = state['posted'].map { |p| p['t'] }.max.to_i
    if (CONFIG['quiet_hours'] || []).include?(Time.now.hour)
      log 'quiet hour'
    elsif Time.now.to_i - last < (CONFIG['min_gap_minutes'] || 58) * 60
      log "last video #{(Time.now.to_i - last) / 60} min ago, waiting"
    else
      post_video(state)
    end
  when 'post' then post_video(state)
  when 'setup' then setup
  when 'check' then check
  when 'top'
    candidates(state).first((ARGV[1] || 15).to_i).each do |v|
      puts format('%8.0f  %-22s %4.0fh %8d views  %s', v[:score], v[:source]['name'], (Time.now - v[:time]) / 3600, v[:views], v[:title])
    end
  else
    abort 'usage: ruby funnyvids.rb tick|post|top|setup|check [--dry-run]'
  end
rescue StandardError => e
  log "ERROR #{e.class}: #{e.message}"
  exit 1
ensure
  save_state(state) unless %w[top check].include?(cmd)
end
