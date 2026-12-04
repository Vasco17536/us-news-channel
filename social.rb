# encoding: utf-8
# X (Twitter) and Instagram mirrors — stdlib only. Loaded by usnews.rb and funnyvids.rb, which define
# CONFIG, HANDLE, DRY, DIR and log(). Each platform keeps its own sent-list in the channel's state file
# and picks the best recent Telegram story it has not had yet, so it does not matter which runner
# (Mac or GitHub Actions) posted to Telegram.
#
# Channel config:
#   "x":         {"enabled": true, "env": "X_NEWS",  "min_score": 9, "max_per_day": 12, "min_gap_minutes": 60}
#   "instagram": {"enabled": true, "env": "IG_NEWS", "min_score": 9, "max_per_day": 5,  "min_gap_minutes": 150,
#                 "digest": true, "hashtags": "#news #usa", "card": {"brand": "US NEWS NOW", "accent": "#d0122d", "bg": "#0b2a63"}}
# Secrets (env):
#   X_API_KEY, X_API_SECRET (the app), <env>_ACCESS_TOKEN, <env>_ACCESS_SECRET (the account)
#   <env>_USER_ID, <env>_ACCESS_TOKEN for Instagram; IG_GRAPH_VERSION optional
#   MEDIA_REMOTE / MEDIA_REPO optional: where card images are pushed (default: this repo's origin, branch `media`)

require 'openssl'
require 'base64'
require 'securerandom'
require 'open3'
require 'tmpdir'
require 'fileutils'

# ---------------------------------------------------------------- shared
def pct(s)
  s.to_s.b.gsub(/[^A-Za-z0-9\-._~]/) { format('%%%02X', $&.ord) }
end

def env_s(name)
  ENV[name].to_s.strip
end

# true when the platform may post now: enabled, gap since last post passed, daily cap not reached
def mirror_open?(state, key, conf)
  return false unless conf['enabled']
  return false if (conf['quiet_hours'] || CONFIG['quiet_hours'] || []).include?(Time.now.hour)
  now = Time.now.to_i
  sent = (state[key] ||= [])
  sent.select! { |s| now - s['t'] < 3 * 86_400 }
  return false if sent.any? { |s| now - s['t'] < (conf['min_gap_minutes'] || 60) * 60 }
  sent.count { |s| now - s['t'] < 86_400 } < (conf['max_per_day'] || 10)
end

# best Telegram story of the last `max_age_minutes` this platform has not had, above min_score
def mirror_pick(state, key, conf)
  done = state[key].map { |s| s['link'] }
  now = Time.now.to_i
  state['posted'].select do |p|
    now - p['t'] < (conf['max_age_minutes'] || 120) * 60 && !done.include?(p['link']) &&
      (DRY || p['msg_id'].to_i > 0) && (p['score'].to_f >= (conf['min_score'] || 9) || p['breaking'])
  end.max_by { |p| [p['breaking'] ? 1 : 0, p['score'].to_f] }
end

def mirror_mark(state, key, link, id)
  (state[key] ||= []) << { 't' => Time.now.to_i, 'link' => link, 'id' => id.to_s }
end

def tg_post_url(p)
  p['msg_id'].to_i > 0 ? "https://t.me/#{HANDLE}/#{p['msg_id']}" : "https://t.me/#{HANDLE}"
end

def news_tags(p, n)
  p['tags'].to_s.split.first(n).join(' ')
end

# ---------------------------------------------------------------- X
def x_conf
  CONFIG['x'] || {}
end

def x_creds
  pre = (x_conf['env'] || 'X').upcase
  { key: env_s('X_API_KEY'), secret: env_s('X_API_SECRET'),
    token: env_s("#{pre}_ACCESS_TOKEN"), token_secret: env_s("#{pre}_ACCESS_SECRET") }
end

def x_ready?
  x_creds.values.none?(&:empty?)
end

# OAuth 1.0a user-context header; JSON bodies are not part of the signature
def x_auth(method, url, query = {})
  c = x_creds
  oauth = { 'oauth_consumer_key' => c[:key], 'oauth_nonce' => SecureRandom.hex(16), 'oauth_signature_method' => 'HMAC-SHA1',
            'oauth_timestamp' => Time.now.to_i.to_s, 'oauth_token' => c[:token], 'oauth_version' => '1.0' }
  params = oauth.merge(query.map { |k, v| [k.to_s, v.to_s] }.to_h)
  base = [method, pct(url), pct(params.map { |k, v| [pct(k), pct(v)] }.sort.map { |k, v| "#{k}=#{v}" }.join('&'))].join('&')
  oauth['oauth_signature'] = Base64.strict_encode64(OpenSSL::HMAC.digest('sha1', "#{pct(c[:secret])}&#{pct(c[:token_secret])}", base))
  'OAuth ' + oauth.map { |k, v| %(#{pct(k)}="#{pct(v)}") }.join(', ')
end

def x_request(method, url, body = nil, query = {})
  uri = URI(url)
  uri.query = URI.encode_www_form(query) unless query.empty?
  req = method == 'POST' ? Net::HTTP::Post.new(uri) : Net::HTTP::Get.new(uri)
  req['Authorization'] = x_auth(method, url, query)
  if body
    req['Content-Type'] = 'application/json'
    req.body = body.to_json
  end
  res = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 8, read_timeout: 20) { |h| h.request(req) }
  j = (JSON.parse(res.body) rescue {})
  raise "X #{res.code}: #{j['detail'] || j['title'] || res.body.to_s[0, 200]}" unless res.is_a?(Net::HTTPSuccess)
  j
end

# X counts every URL as 23 and most non-Latin characters (emoji, CJK) as 2
def x_len(text)
  text.gsub(%r{https?://\S+}, 'u' * 23).each_char.sum { |ch| ch.ord <= 0x10FF || (0x2000..0x200D).cover?(ch.ord) ? 1 : 2 }
end

def x_cut(s, max)
  return s if x_len(s) <= max
  out = +''
  s.each_char { |ch| break if x_len(out + ch) > max - 1; out << ch }
  out.rstrip + '…'
end

def x_post(text, reply_to: nil)
  raise "post too long for X (#{x_len(text)})" if x_len(text) > 280
  if DRY
    log "DRY-RUN x (#{x_len(text)}/280):\n#{text}\n#{'-' * 60}"
    return '0'
  end
  body = { text: text }
  body[:reply] = { in_reply_to_tweet_id: reply_to } if reply_to
  id = x_request('POST', 'https://api.x.com/2/tweets', body).dig('data', 'id')
  log "posted to X: https://x.com/i/status/#{id}"
  id
end

def x_story_text(p)
  head = p['breaking'] ? '🚨 BREAKING: ' : "#{CONFIG['share_prefix'] || '🇺🇸'} "
  srcs = Array(p['srcs']).first(3)
  tail = "\n\n" + (srcs.size > 1 ? "Reported by #{srcs.join(', ')}.\n" : '') +
         "#{news_tags(p, 2)}\n\nLive feed 👉 #{tg_post_url(p)}"
  head + x_cut(p['title'].to_s, 278 - x_len(head + tail)) + tail
end

# called from usnews.rb on every tick
def x_tick(state)
  return unless x_conf['enabled'] && (DRY || x_ready?)
  return unless mirror_open?(state, 'x_sent', x_conf)
  p = mirror_pick(state, 'x_sent', x_conf)
  return unless p
  id = x_post(x_story_text(p))
  mirror_mark(state, 'x_sent', p['link'], id)
rescue StandardError => e
  log "x skipped: #{e.message}"
end

# evening digest: top 3 headlines + link to the full Telegram digest
def x_digest(top, url, intro)
  return unless x_conf['enabled'] && x_conf.fetch('digest', true) && (DRY || x_ready?)
  outro = "\n\nAll of today's stories 👉 #{url}"
  items = top.first(3).each_with_index.map { |p, i| "#{i + 1}. #{x_cut(p['title'].to_s, 90)}" }
  items.pop while items.size > 1 && x_len(intro + items.join("\n") + outro) > 280
  x_post(intro + items.join("\n") + outro)
rescue StandardError => e
  log "x digest skipped: #{e.message}"
end

def x_check
  abort "X keys missing: set X_API_KEY, X_API_SECRET, #{(x_conf['env'] || 'X').upcase}_ACCESS_TOKEN/_ACCESS_SECRET" unless x_ready?
  me = x_request('GET', 'https://api.x.com/2/users/me')['data']
  log "X: logged in as @#{me['username']} (#{me['name']}), enabled in config: #{!!x_conf['enabled']}"
end

# ---------------------------------------------------------------- cards (Instagram images)
def ig_conf
  CONFIG['instagram'] || {}
end

CHROME_CANDIDATES = [ENV['CHROME_BIN'], 'google-chrome', 'google-chrome-stable', 'chromium', 'chromium-browser',
                     '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
                     '/Applications/Chromium.app/Contents/MacOS/Chromium'].compact.freeze

def which(cmd)
  return (File.executable?(cmd) ? cmd : nil) if cmd.include?('/')
  out, st = Open3.capture2('sh', '-c', 'command -v "$1"', '_', cmd)
  st.success? && !out.strip.empty? ? out.strip : nil
end

def chrome_bin
  @chrome_bin ||= CHROME_CANDIDATES.lazy.map { |c| which(c) }.find(&:itself)
end

def jpeg?(path)
  File.size?(path) && File.binread(path, 2) == "\xFF\xD8".b
end

def to_jpeg(png, jpg)
  if (m = which('magick') || which('convert'))
    system(m, png, '-background', 'white', '-flatten', '-quality', '90', jpg)
  elsif which('sips')
    system('sips', '-s', 'format', 'jpeg', '-s', 'formatOptions', '90', png, '--out', jpg, out: File::NULL)
  end
  raise 'no PNG→JPEG converter (install ImageMagick)' unless jpeg?(jpg)
end

def render_card(html, jpg)
  raise 'no Chrome/Chromium found for card rendering (set CHROME_BIN)' unless chrome_bin
  Dir.mktmpdir do |d|
    File.write(File.join(d, 'card.html'), html)
    png = File.join(d, 'card.png')
    args = [chrome_bin, '--headless=new', '--disable-gpu', '--no-sandbox', '--hide-scrollbars', '--force-device-scale-factor=1',
            '--window-size=1080,1350', '--default-background-color=00000000', "--screenshot=#{png}", "file://#{d}/card.html"]
    _, err, st = Open3.capture3(*args)
    raise "chrome failed: #{err[0, 200]}" unless st.success? && File.size?(png)
    to_jpeg(png, jpg)
  end
  jpg
end

def card_style
  c = ig_conf['card'] || {}
  { brand: c['brand'] || CONFIG['channel_title'].to_s.gsub(/[^\x20-\x7E]/, '').strip.upcase,
    accent: c['accent'] || '#d0122d', bg: c['bg'] || '#0b2a63', bg2: c['bg2'] || '#13398a' }
end

# one 1080×1350 (4:5) slide; no emoji on the image, runners have no colour emoji font
def card_html(kicker:, title:, foot:, number: nil, red: false)
  s = card_style
  size = title.size <= 60 ? 84 : title.size <= 100 ? 70 : title.size <= 150 ? 58 : 50
  <<~HTML
    <!DOCTYPE html><html><head><meta charset="utf-8"><style>
    *{margin:0;box-sizing:border-box}
    html,body{width:1080px;height:1350px;overflow:hidden}
    body{font-family:"Helvetica Neue",Helvetica,Arial,"Liberation Sans","DejaVu Sans",sans-serif;color:#fff;
      background:linear-gradient(160deg,#{s[:bg2]} 0%,#{s[:bg]} 55%,#050c1d 100%);padding:90px 84px;display:flex;flex-direction:column}
    .brand{font-weight:900;letter-spacing:.14em;font-size:34px;display:flex;align-items:center;gap:18px}
    .brand i{display:block;width:16px;height:16px;border-radius:50%;background:#{s[:accent]}}
    .rule{height:6px;background:#fff;margin:34px 0 0;opacity:.9}
    .kicker{margin-top:70px;align-self:flex-start;font-weight:800;letter-spacing:.12em;font-size:30px;padding:12px 22px;
      background:#{red ? s[:accent] : 'rgba(255,255,255,.14)'};border-radius:6px;text-transform:uppercase}
    .num{font-weight:900;font-size:150px;line-height:1;color:#{s[:accent]};margin-top:50px}
    h1{margin-top:44px;font-weight:800;font-size:#{size}px;line-height:1.12;letter-spacing:-.01em}
    .grow{flex:1}
    .foot{font-size:30px;line-height:1.45;opacity:.85;border-top:2px solid rgba(255,255,255,.25);padding-top:30px}
    .cta{margin-top:18px;font-weight:800;font-size:32px;opacity:1}
    </style></head><body>
    <div class="brand"><i></i>#{esc(s[:brand])}</div><div class="rule"></div>
    <div class="kicker">#{esc(kicker)}</div>
    #{number ? %(<div class="num">#{number}</div>) : ''}
    <h1>#{esc(title)}</h1>
    <div class="grow"></div>
    <div class="foot">#{esc(foot)}<div class="cta">Full feed: link in bio &rarr; Telegram @#{esc(HANDLE)}</div></div>
    </body></html>
  HTML
end

def story_card(p, jpg)
  srcs = Array(p['srcs']).first(4)
  render_card(card_html(kicker: p['breaking'] ? 'Breaking' : p['cat'].to_s, title: p['title'].to_s, red: !!p['breaking'],
                        foot: srcs.empty? ? Time.at(p['t']).strftime('%B %-d') : "Reported by #{srcs.join(' · ')}"), jpg)
end

# ---------------------------------------------------------------- media hosting
# Pushes the images as a one-commit orphan branch `media` without touching the working tree and returns
# raw.githubusercontent.com URLs pinned to that commit. Needs a public repo (or MEDIA_REMOTE/MEDIA_REPO).
def media_repo
  return env_s('MEDIA_REPO') unless env_s('MEDIA_REPO').empty?
  return env_s('GITHUB_REPOSITORY') unless env_s('GITHUB_REPOSITORY').empty?
  url, = Open3.capture2('git', '-C', DIR, 'remote', 'get-url', 'origin')
  url[%r{github\.com[:/](.+?)(?:\.git)?\s*\z}, 1] or raise 'cannot tell the GitHub repo for media: set MEDIA_REPO=owner/name'
end

def git!(*args, stdin: nil)
  out, err, st = Open3.capture3('git', '-C', DIR, '-c', 'user.name=usnews-bot', '-c', 'user.email=usnews@users.noreply.github.com',
                                *args, stdin_data: stdin.to_s)
  raise "git #{args.first}: #{err.strip[0, 200]}" unless st.success?
  out.strip
end

def host_media(files)
  entries = files.map { |f| "100644 blob #{git!('hash-object', '-w', f)}\t#{File.basename(f)}" }
  tree = git!('mktree', stdin: entries.join("\n") + "\n")
  commit = git!('commit-tree', tree, '-m', 'instagram media')
  remote = env_s('MEDIA_REMOTE').empty? ? 'origin' : env_s('MEDIA_REMOTE')
  git!('push', '-qf', remote, "#{commit}:refs/heads/media")
  urls = files.map { |f| "https://raw.githubusercontent.com/#{media_repo}/#{commit}/#{File.basename(f)}" }
  # wait until the CDN serves the first file, Instagram fetches it right away
  10.times do
    break if Net::HTTP.get_response(URI(urls.first)).is_a?(Net::HTTPSuccess)
    sleep 2
  end
  urls
end

# ---------------------------------------------------------------- Instagram Graph API
IG_API = "https://graph.facebook.com/#{ENV['IG_GRAPH_VERSION'].to_s.strip.empty? ? 'v24.0' : ENV['IG_GRAPH_VERSION'].strip}".freeze

def ig_creds
  pre = (ig_conf['env'] || 'IG').upcase
  { uid: env_s("#{pre}_USER_ID"), token: env_s("#{pre}_ACCESS_TOKEN") }
end

def ig_ready?
  ig_creds.values.none?(&:empty?)
end

def ig_call(method, path, params = {})
  uri = URI("#{IG_API}/#{path}")
  params = params.merge(access_token: ig_creds[:token])
  res = if method == :get
          uri.query = URI.encode_www_form(params)
          Net::HTTP.get_response(uri)
        else
          Net::HTTP.post_form(uri, params)
        end
  j = (JSON.parse(res.body) rescue {})
  raise "Instagram #{path.sub(/\A\d+/, '<id>')}: #{j.dig('error', 'message') || res.code}" if j['error'] || !res.is_a?(Net::HTTPSuccess)
  j
end

def ig_wait(container)
  20.times do
    st = ig_call(:get, container, fields: 'status_code')['status_code']
    return if st == 'FINISHED'
    raise "Instagram container #{st}" if %w[ERROR EXPIRED].include?(st)
    sleep 3
  end
  raise 'Instagram container not ready after 60 s'
end

def ig_publish(urls, caption)
  uid = ig_creds[:uid]
  if urls.size == 1
    c = ig_call(:post, "#{uid}/media", image_url: urls.first, caption: caption)['id']
  else
    kids = urls.map { |u| ig_call(:post, "#{uid}/media", image_url: u, is_carousel_item: true)['id'] }
    kids.each { |k| ig_wait(k) }
    c = ig_call(:post, "#{uid}/media", media_type: 'CAROUSEL', children: kids.join(','), caption: caption)['id']
  end
  ig_wait(c)
  id = ig_call(:post, "#{uid}/media_publish", creation_id: c)['id']
  log "posted to Instagram: media #{id}"
  id
end

def ig_caption(lines)
  text = (lines + ['', ig_conf['hashtags'].to_s]).join("\n").strip
  text.size > 2100 ? text[0, 2100] : text
end

def ig_story_caption(p)
  head = p['breaking'] ? '🚨 BREAKING' : "#{CONFIG['share_prefix'] || '🇺🇸'} #{p['cat']}"
  lines = [head, '', p['title'].to_s]
  lines += ['', p['sum'].to_s] unless p['sum'].to_s.empty?
  srcs = Array(p['srcs']).first(4)
  lines += ['', "📰 Reported by #{srcs.join(', ')}"] unless srcs.empty?
  lines += ['', "⚡ Every story as it breaks: link in bio → Telegram @#{HANDLE}", news_tags(p, 3)]
  ig_caption(lines)
end

def out_dir
  File.join(DIR, 'out').tap { |d| FileUtils.mkdir_p(d) }
end

# render, host, publish; in dry runs only renders (if Chrome is there) and prints the caption
def ig_send(state, key_link, html_slides, caption)
  files = html_slides.each_with_index.map do |h, i|
    render_card(h, File.join(out_dir, "card-#{Time.now.strftime('%Y%m%d-%H%M%S')}-#{i}.jpg"))
  end
  if DRY
    log "DRY-RUN instagram (#{files.size} image#{files.size > 1 ? 's' : ''}: #{files.map { |f| File.basename(f) }.join(', ')}):\n#{caption}\n#{'-' * 60}"
    mirror_mark(state, 'ig_sent', key_link, '0')
    return '0'
  end
  id = ig_publish(host_media(files), caption)
  mirror_mark(state, 'ig_sent', key_link, id)
  id
ensure
  files&.each { |f| File.delete(f) if File.exist?(f) } unless DRY
end

def ig_digest_due?(state)
  hour = CONFIG['evening_digest_hour']
  return false unless hour && ig_conf.fetch('digest', true)
  now = Time.now
  state['done'] ||= {}
  state['done']['ig_digest'] != now.strftime('%Y-%m-%d') && now.hour >= hour && now.hour < hour + 3
end

def ig_digest(state)
  recent = state['posted'].select { |p| Time.now.to_i - p['t'] < 15 * 3600 }
  top = recent.sort_by { |p| -p['score'].to_f }.first(5)
  return log('instagram digest skipped: fewer than 3 stories') if top.size < 3
  title = (defined?(DIGEST_TITLE) ? DIGEST_TITLE : CONFIG['digest_title'] || 'TODAY IN AMERICA').gsub(/<[^>]+>/, '').gsub(/[^\x20-\x7E—]/, '').split('—').first.strip
  date = Time.now.strftime('%A, %B %-d')
  slides = [card_html(kicker: date, title: "#{title}: the #{top.size} stories that mattered", foot: 'Swipe for the stories →', red: true)]
  top.each_with_index do |p, i|
    slides << card_html(kicker: p['cat'].to_s, number: i + 1, title: p['title'].to_s,
                        foot: Array(p['srcs']).empty? ? '' : "Reported by #{Array(p['srcs']).first(4).join(' · ')}")
  end
  lines = ["#{CONFIG['share_prefix'] || '🇺🇸'} #{title.split.map(&:capitalize).join(' ')} — #{date}", '']
  lines += top.each_with_index.map { |p, i| "#{i + 1}. #{p['title']}" }
  lines += ['', "⚡ Get every story as it breaks: link in bio → Telegram @#{HANDLE}"]
  ig_send(state, "digest-#{Time.now.strftime('%Y-%m-%d')}", slides, ig_caption(lines))
  state['done']['ig_digest'] = Time.now.strftime('%Y-%m-%d') unless DRY
end

def ig_tick(state)
  return unless ig_conf['enabled'] && (DRY || ig_ready?)
  return log('instagram waiting: no Chrome on this runner') unless chrome_bin # the next GitHub Actions run will do it
  return ig_digest(state) if ig_digest_due?(state)
  return unless mirror_open?(state, 'ig_sent', ig_conf)
  p = mirror_pick(state, 'ig_sent', ig_conf)
  return unless p
  slide = card_html(kicker: p['breaking'] ? 'Breaking' : p['cat'].to_s, title: p['title'].to_s, red: !!p['breaking'],
                    foot: Array(p['srcs']).empty? ? '' : "Reported by #{Array(p['srcs']).first(4).join(' · ')}")
  ig_send(state, p['link'], [slide], ig_story_caption(p))
rescue StandardError => e
  log "instagram skipped: #{e.message}"
end

def ig_check
  abort "Instagram keys missing: set #{(ig_conf['env'] || 'IG').upcase}_USER_ID and _ACCESS_TOKEN" unless ig_ready?
  me = ig_call(:get, ig_creds[:uid], fields: 'username,followers_count,media_count')
  lim = ig_call(:get, "#{ig_creds[:uid]}/content_publishing_limit", fields: 'quota_usage,config')['data']&.first || {}
  log "Instagram: @#{me['username']}, #{me['followers_count']} followers, #{me['media_count']} posts; " \
      "API posts in last 24h: #{lim['quota_usage']}/#{lim.dig('config', 'quota_total')}; " \
      "enabled in config: #{!!ig_conf['enabled']}; card renderer: #{chrome_bin || 'none'}; media repo: #{(media_repo rescue $!.message)}"
end

# preview: render the current best story (or a sample) into out/ without publishing
def card_preview(state)
  p = state['posted'].max_by { |x| [x['t'] > Time.now.to_i - 86_400 ? 1 : 0, x['score'].to_f] } ||
      { 'title' => 'Senate passes stopgap bill hours before shutdown deadline', 'cat' => 'Politics', 't' => Time.now.to_i,
        'srcs' => ['NPR', 'CBS News', 'Fox News', 'NYT'], 'breaking' => false }
  f = story_card(p, File.join(out_dir, 'card-preview.jpg'))
  log "card written: #{f}"
end

def social_tick(state)
  x_tick(state)
  ig_tick(state)
end
