#!/usr/bin/ruby
# encoding: utf-8
# US News Telegram channel bot — stdlib only (works with macOS system Ruby 2.6+).
#
#   ruby usnews.rb tick [--dry-run]   # run every 5 min: post 1 key story (+ brief/digest/poll when due)
#   ruby usnews.rb post [--dry-run]   # post the top unposted story now
#   ruby usnews.rb top  [N]           # print the current ranking, posts nothing
#   ruby usnews.rb brief|digest|poll [--dry-run]
#   ruby usnews.rb setup [--dry-run]  # set channel title/description, post + pin welcome message
#   ruby usnews.rb check              # verify token and admin rights in the channel
#   ruby usnews.rb social [--dry-run] # X + Instagram mirrors only (also part of tick), see social.rb
#   ruby usnews.rb x-check | ig-check # verify X / Instagram keys
#   ruby usnews.rb card               # render a sample Instagram card into out/

Encoding.default_external = Encoding::UTF_8
require 'net/http'
require 'uri'
require 'json'
require 'time'
require 'cgi'
require 'set'
require 'rexml/document'

DIR    = File.expand_path(__dir__)
DRY = ARGV.include?('--dry-run')
# BOT_CONFIG=channels/games.json runs the same engine for another channel, with its own history file
if (BOT_CONFIG = ENV['BOT_CONFIG'].to_s.strip) != ''
  CONFIG = JSON.parse(File.read(File.expand_path(BOT_CONFIG, DIR)))
  name = File.basename(BOT_CONFIG, '.json')
  STATE_FILE = File.join(DIR, DRY ? "state-#{name}.dryrun.json" : "state-#{name}.json")
else
  CONFIG = JSON.parse(File.read(File.join(DIR, File.exist?(File.join(DIR, 'config.json')) ? 'config.json' : 'config.example.json')))
  STATE_FILE = File.join(DIR, DRY ? 'state.dryrun.json' : 'state.json') # dry runs keep their own history
end
ENV['TZ'] = CONFIG['timezone'] || 'America/New_York'
TOKEN = (ENV['TELEGRAM_BOT_TOKEN'].to_s.strip.empty? ? CONFIG['bot_token'] : ENV['TELEGRAM_BOT_TOKEN']).to_s.strip
CHANNEL = CONFIG['channel']
HANDLE = CHANNEL.to_s.sub(/\A@/, '')

def log(msg)
  puts "[#{Time.now.strftime('%Y-%m-%d %H:%M:%S %Z')}] #{msg}"
  $stdout.flush
end

require_relative 'social' # X and Instagram mirrors, switched on per channel in the config

# ---------------------------------------------------------------- state
def load_state
  s = File.exist?(STATE_FILE) ? JSON.parse(File.read(STATE_FILE)) : {}
  s['posted'] ||= []
  s['seen_links'] ||= []
  s['done'] ||= {}
  s
end

def save_state(s)
  cutoff = Time.now.to_i - 4 * 86_400
  s['posted'].select! { |p| p['t'] > cutoff }
  s['seen_links'] = s['seen_links'].last(3000)
  File.write(STATE_FILE + '.tmp', JSON.pretty_generate(s))
  File.rename(STATE_FILE + '.tmp', STATE_FILE)
end

# ---------------------------------------------------------------- fetching
def http_get(url, limit = 4)
  uri = URI(url)
  Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https', open_timeout: 8, read_timeout: 12) do |h|
    req = Net::HTTP::Get.new(uri)
    req['User-Agent'] = 'Mozilla/5.0 (compatible; USNewsDigestBot/1.0)'
    req['Accept'] = 'application/rss+xml, application/xml, text/xml, */*'
    res = h.request(req)
    return http_get(URI.join(url, res['location']).to_s, limit - 1) if res.is_a?(Net::HTTPRedirection) && limit > 0
    raise "HTTP #{res.code}" unless res.is_a?(Net::HTTPSuccess)
    res.body.force_encoding('UTF-8').scrub('')
  end
end

ENTITIES = { 'nbsp' => ' ', 'ldquo' => '“', 'rdquo' => '”', 'lsquo' => '‘', 'rsquo' => '’', 'mdash' => '—',
             'ndash' => '–', 'hellip' => '…', 'amp' => '&', 'quot' => '"', 'apos' => "'", 'lt' => '<', 'gt' => '>' }.freeze

def clean(text)
  t = text.to_s.gsub(/<!\[CDATA\[|\]\]>/, '')
  2.times { t = CGI.unescapeHTML(t).gsub(/&([a-z]+);/i) { ENTITIES[$1.downcase] || $& } }
  t.gsub(/<[^>]+>/, ' ').gsub(/\s+/, ' ').strip
end

def parse_feed(xml, source)
  xml = xml.gsub(/&(?!(amp|lt|gt|quot|apos|#\d+|#x\h+);)/, '&amp;') # tolerate HTML entities like &nbsp;
  doc = REXML::Document.new(xml)
  items = []
  doc.elements.each('//item | //entry') do |e|
    title = clean(e.elements['title']&.text)
    link = e.elements['link']&.text.to_s.strip
    link = e.elements['link']&.attributes&.[]('href').to_s if link.empty?
    desc = clean(e.elements['description']&.text || e.elements['summary']&.text || e.elements['content']&.text)
    date = e.elements['pubDate']&.text || e.elements['published']&.text || e.elements['updated']&.text || e.elements['dc:date']&.text
    t = (Time.parse(date) rescue nil)
    next if title.empty? || link.empty? || t.nil?
    items << { title: title, link: link, desc: desc, time: t, source: source }
  end
  items
end

def fetch_all
  threads = CONFIG['feeds'].map do |f|
    Thread.new do
      begin
        items = parse_feed(http_get(f['url']), f['name'])
        # general-news feeds (e.g. a national wire) carry a topic filter so only on-topic stories get through
        if f['filter']
          re = Regexp.new(f['filter'], Regexp::IGNORECASE)
          items.select! { |i| i[:title] =~ re }
        end
        items.each { |i| i[:boost] = f['boost'].to_f } if f['boost']
        items
      rescue StandardError => e
        log "feed failed: #{f['name']} #{f['url']} — #{e.class}: #{e.message[0, 80]}"
        []
      end
    end
  end
  threads.flat_map(&:value)
end

# ---------------------------------------------------------------- relevance
STOP = %w[the a an and or of to in on for with from at by as is are was were be been has have had it its this that
          after over into about amid says said new will would could more than not but how why what who when where
          his her their they them he she you your our out up down off just also year years first last news live
          updates update video watch report reports].to_set

def words_re(list)
  /\b(#{list.join('|')})\b/i
end

FOREIGN = words_re(%w[ukrain\w* russia\w* kremlin putin zelensk\w* gaza israel\w* hamas hezbollah iran\w* syria\w* china chinese
                      beijing taiwan india\w* pakistan\w* britain british london france french paris german\w* berlin europe\w*
                      japan\w* korea\w* africa\w* nigeria\w* sudan\w* brazil\w* venezuela\w* mexico mexican canada canadian
                      australia\w* pope vatican nato ethiopia\w* yemen\w* afghan\w* philippin\w* haiti\w* alps swiss
                      switzerland ital\w* spain spanish])
US_TERMS = Regexp.union(
  words_re(['u\.s', 'usa', 'america\w*', 'trump', 'vance', 'white house', 'congress\w*', 'senat\w*', 'house (speaker|vote\w*|passes|republicans|democrats|gop)', 'pentagon',
            'federal', 'supreme court', 'gop', 'republican\w*', 'democrat\w*', 'governor', 'state department', 'fbi', 'doj',
            'border', 'tariff\w*', 'washington', 'new york', 'california', 'texas', 'florida', 'chicago', 'biden', 'homeland']),
  /\b(US|ICE|Fed)\b/ # case-sensitive: "us"/"ice" as plain words are not US signals
)

# evergreen / service / opinion pieces are not "key news"
SOFT = CONFIG['soft_patterns'] ? words_re(CONFIG['soft_patterns']) : words_re(['\d+ (\S+ ){0,3}(ways|things|mistakes|tips|questions|reasons|signs|habits|places|best)', 'why (you|a|an)',
                 'how to', 'best \w+ (for|of)', 'horoscope\w*', 'recipe\w*', 'quiz', 'opinion', 'op-ed', 'review',
                 'makes sense for', 'deals?', 'gift guide', 'should you'])
SOFT_LINK = CONFIG['soft_link'] ? Regexp.new(CONFIG['soft_link'], Regexp::IGNORECASE) : %r{/(opinion|opinions|commentary|sponsored|select|shopping|essentials|deals|underscored|video|personal-finance|money)/}i
COMMON_ENT = %w[Trump Senate House Congress White GOP Republicans Republican Democrats Democratic Democrat Supreme Court
                Pentagon Federal America American Americans President Biden Vance Here What The New Day Year].to_set

US_FILTER = CONFIG.fetch('us_filter', true)
COMMON_ENT.merge(CONFIG['common_entities']) if CONFIG['common_entities']

US_CATEGORIES = [
  ['🏛', 'Politics',    /\b(trump|vance|congress|senate|senator|house|white house|election|vote|voter|gop|republican|democrat|governor|supreme court|justice|campaign|biden|lawmaker|bill|shutdown|cabinet|administration|redistricting)\b/i],
  ['💵', 'Economy',     /\b(fed|federal reserve|inflation|jobs|unemployment|stock|stocks|market|markets|dow|nasdaq|s&p|tariff|tariffs|economy|economic|prices|wall street|layoffs|recession|gdp|rates|mortgage)\b/i],
  ['🪖', 'Defense',     /\b(military|pentagon|troops|army|navy|national guard|veterans|hegseth|soldiers)\b/i],
  ['🛂', 'Immigration', /\b(immigra\w*|(?-i:ICE)|deport\w*|border|migrant\w*|asylum|visa)\b/i],
  ['🚔', 'Crime',      /\b(shooting|shot|killed|murder|police|arrest\w*|charged|trial|verdict|sentenced|fbi|suspect|crime|court|jury|indicted|lawsuit|sue\w*|execution)\b/i],
  ['🌪', 'Weather',     /\b(storm|storms|hurricane|tornado|snow|blizzard|flood\w*|wildfire|fire|heat|winter weather|earthquake|weather)\b/i],
  ['💻', 'Tech',        /\b(ai|tech|apple|google|meta|microsoft|openai|tesla|musk|tiktok|cyber|hack\w*|chip\w*|nvidia|amazon|encryption)\b/i],
  ['🩺', 'Health',      /\b(health|covid|flu|measles|vaccine\w*|cdc|fda|hospital|medicaid|medicare|outbreak|drug|cancer)\b/i]
].freeze
CATEGORIES = CONFIG['categories'] ? CONFIG['categories'].map { |e, n, re| [e, n, Regexp.new(re, Regexp::IGNORECASE)] } : US_CATEGORIES
DEFAULT_CATEGORY = CONFIG['default_category'] || ['🇺🇸', 'USA']
BREAKING = CONFIG['breaking_regex'] ? Regexp.new(CONFIG['breaking_regex'], Regexp::IGNORECASE) :
           /\b(breaking|dead|killed|shooting|explosion|crash|evacuat\w*|emergency|indicted|resigns?|dies|wins|verdict)\b/i
TAGLINE = CONFIG['tagline'] || 'key US news every 5 min'
# translated channels (e.g. a Russian twin of an English one): same feeds, posts machine-translated
LANG = CONFIG['translate_to']
LABELS = { 'breaking' => '🚨 <b>BREAKING</b>', 'full_story' => '📖 Full story', 'share' => '📤 Share',
           'forward' => '📤 Know someone who needs this? Forward this post.', 'share_digest' => '📤 Share this digest',
           'happening_now' => 'happening now', 'in_days' => 'in %d days', 'tomorrow' => 'tomorrow' }.merge(CONFIG['labels'] || {})
RU_DAYS = %w[воскресенье понедельник вторник среда четверг пятница суббота].freeze
RU_MONTHS = %w[января февраля марта апреля мая июня июля августа сентября октября ноября декабря].freeze

def tr(text)
  return text if LANG.nil? || text.to_s.strip.empty?
  @tr_cache ||= {}
  @tr_cache[text] ||= begin
    uri = URI("https://translate.googleapis.com/translate_a/single?client=gtx&sl=auto&tl=#{LANG}&dt=t")
    res = Net::HTTP.post_form(uri, 'q' => text)
    raise "translate HTTP #{res.code}" unless res.is_a?(Net::HTTPSuccess)
    out = JSON.parse(res.body)[0].map { |seg| seg[0] }.join.strip
    raise 'translate returned nothing' if out.empty?
    out
  end
end

def long_date(t = Time.now)
  return "#{RU_DAYS[t.wday].capitalize}, #{t.day} #{RU_MONTHS[t.month - 1]}" if LANG == 'ru'
  t.strftime('%A, %B %-d')
end

def tokens(title)
  title.downcase.gsub(/[’']s\b/, '').scan(/[[:alnum:]]+/).reject { |w| w.size < 3 || STOP.include?(w) }.to_set
end

def entities(title)
  title.scan(/[[:alpha:]][[:alnum:]’']+/).drop(1)
       .select { |w| w =~ /\A[[:upper:]]/ && w.size >= 3 && !COMMON_ENT.include?(w) && !STOP.include?(w.downcase) }
       .map { |w| w.downcase.sub(/[’']s\z/, '') }.to_set
end

def similar?(a, b)
  return false if a.empty? || b.empty?
  inter = (a & b).size
  inter.to_f / (a | b).size >= 0.28 || inter >= 4
end

EXCLUDE = CONFIG['exclude_regex'] && Regexp.new(CONFIG['exclude_regex'], Regexp::IGNORECASE)
# extra score for stories on topics a channel wants more of: [[regex, points], ...]
TOPIC_BOOSTS = (CONFIG['topic_boosts'] || []).map { |re, pts| [Regexp.new(re, Regexp::IGNORECASE), pts.to_f] }

def hard_news?(i)
  i[:title] !~ SOFT && i[:link] !~ SOFT_LINK && !(EXCLUDE && i[:title] =~ EXCLUDE)
end

def us_story?(title, desc)
  return true unless US_FILTER
  return true unless "#{title} #{desc}" =~ FOREIGN
  !!(title =~ US_TERMS)
end

def category(text)
  CATEGORIES.each { |emoji, name, re| return [emoji, name] if text =~ re }
  DEFAULT_CATEGORY
end

def clusters(items)
  now = Time.now
  max_age = (CONFIG['max_age_hours'] || 8) * 3600
  fresh = items.select { |i| now - i[:time] < max_age && now - i[:time] > -600 && hard_news?(i) && us_story?(i[:title], i[:desc]) }
  groups = []
  fresh.sort_by { |i| -i[:time].to_i }.each do |it|
    tk = tokens(it[:title])
    g = groups.find { |c| similar?(c[:tokens], tk) }
    if g
      g[:items] << it
      g[:tokens] |= tk if g[:items].size <= 3
    else
      groups << { tokens: tk, items: [it] }
    end
  end
  groups.each do |g|
    srcs = g[:items].map { |i| i[:source] }.uniq
    newest = g[:items].map { |i| i[:time] }.max
    age_h = (now - newest) / 3600.0
    lead = g[:items].max_by { |i| [i[:desc].size.clamp(0, 300), -srcs.index(i[:source])] }
    g[:sources] = srcs
    g[:lead] = lead
    g[:age_h] = age_h
    g[:ents] = g[:items].map { |i| entities(i[:title]) }.reduce(Set.new, :|)
    g[:breaking] = srcs.size >= 3 && age_h < 1.5 && lead[:title] =~ BREAKING
    text = "#{lead[:title]} #{lead[:desc]}"
    g[:score] = srcs.size * 3.0 + [3.0 - age_h * 0.5, 0].max + (g[:breaking] ? 2 : 0) +
                g[:items].map { |i| i[:boost].to_f }.max + TOPIC_BOOSTS.sum { |re, pts| text =~ re ? pts : 0 } +
                (US_FILTER && "#{lead[:title]} #{lead[:desc]}" =~ US_TERMS ? 0.5 : 0)
  end
  groups.sort_by { |g| -g[:score] }
end

def already_posted?(state, g)
  now = Time.now.to_i
  return true if g[:items].any? { |i| state['seen_links'].include?(i[:link]) }
  return true if state['posted'].any? { |p| now - p['t'] < 36 * 3600 && similar?(p['tokens'].to_set, g[:tokens]) }
  # topic diversity: same named subject (e.g. "Huang") posted in the last 2h -> wait, unless it's a major multi-source story
  return false if g[:score] >= 11 || g[:ents].empty?
  state['posted'].any? { |p| now - p['t'] < 2 * 3600 && !(g[:ents] & p['ents'].to_a.to_set).empty? }
end

# ---------------------------------------------------------------- formatting
def esc(s)
  CGI.escapeHTML(s.to_s)
end

def summary(lead)
  d = lead[:desc].to_s
  d = '' if d.downcase.start_with?(lead[:title].downcase[0, 40])
  return '' if d.empty?
  return d if d.size <= 260
  cut = d[0, 260]
  i = cut.rindex(/[.!?]\s/)
  i ? cut[0..i].strip : cut[0, cut.rindex(' ') || 260].strip + '…'
end

def hashtags(text, cat)
  tags = ["##{cat.split.map { |w| w[0].upcase + w[1..-1] }.join.gsub(/[^[:alnum:]]/, '')}", CONFIG['base_tag'] || '#USNews']
  if (rules = CONFIG['tag_rules'])
    rules.each { |re, t| tags << t if text =~ Regexp.new(re, Regexp::IGNORECASE) }
    return tags.uniq.first(4).join(' ')
  end
  { /\btrump\b/i => '#Trump', /\bcongress\b/i => '#Congress', /\bsupreme court\b/i => '#SCOTUS',
    /\bfed\b|federal reserve/i => '#Fed', /\bcalifornia\b/i => '#California', /\btexas\b/i => '#Texas',
    /\bflorida\b/i => '#Florida', /new york/i => '#NewYork', /\bhurricane\b/i => '#Hurricane' }.each do |re, t|
    tags << t if text =~ re
  end
  tags.uniq.first(4).join(' ')
end

def share_url(text)
  "https://t.me/share/url?url=#{CGI.escape("https://t.me/#{HANDLE}")}&text=#{CGI.escape(text[0, 200])}"
end

def story_message(g)
  lead = g[:lead]
  emoji, cat = category("#{lead[:title]} #{lead[:desc]}")
  head = g[:breaking] ? LABELS['breaking'] : "#{emoji} <b>#{cat.upcase}</b>"
  links = g[:items].uniq { |i| i[:source] }.first(4).map { |i| %(<a href="#{esc(i[:link])}">#{esc(i[:source])}</a>) }.join(' · ')
  sum = tr(summary(lead))
  title = tr(lead[:title])
  text = "#{head}\n\n<b>#{esc(title)}</b>\n"
  text += "\n#{esc(sum)}\n" unless sum.empty?
  text += "\n📰 #{links}\n#{hashtags("#{lead[:title]} #{lead[:desc]}", cat)}\n\n" \
          "👉 <a href=\"https://t.me/#{HANDLE}\">@#{esc(HANDLE)}</a> — #{esc(TAGLINE)}"
  markup = { inline_keyboard: [[
    { text: LABELS['full_story'], url: lead[:link] },
    { text: LABELS['share'], url: share_url("#{CONFIG['share_prefix'] || '🇺🇸'} #{title}") }
  ]] }
  [text, markup, cat, title, sum]
end

# ---------------------------------------------------------------- telegram
def tg(method, params)
  if DRY
    log "DRY-RUN #{method}:\n#{params[:text] || params[:question] || params.to_json}\n#{'-' * 60}"
    return { 'message_id' => 0 }
  end
  raise 'No bot token: put it in config.json or TELEGRAM_BOT_TOKEN' if TOKEN.to_s.empty? || TOKEN.include?('PASTE')
  uri = URI("https://api.telegram.org/bot#{TOKEN}/#{method}")
  res = Net::HTTP.post(uri, params.to_json, 'Content-Type' => 'application/json')
  body = JSON.parse(res.body)
  unless body['ok']
    if body.dig('parameters', 'retry_after')
      sleep body['parameters']['retry_after'] + 1
      return tg(method, params)
    end
    raise "Telegram #{method} failed: #{body['description']}"
  end
  body['result']
end

def send_html(text, markup: nil, preview_url: nil, silent: false)
  params = { chat_id: CHANNEL, text: text, parse_mode: 'HTML', disable_notification: silent }
  params[:reply_markup] = markup if markup
  params[:link_preview_options] = preview_url ? { url: preview_url, prefer_large_media: true } : { is_disabled: true }
  tg('sendMessage', params)
end

# ---------------------------------------------------------------- bluesky
# Optional: set BSKY_HANDLE and BSKY_APP_PASSWORD (an app password, not the account password)
# to mirror big stories and the evening digest to Bluesky with a link back to the channel.
BSKY_HANDLE = ENV['BSKY_HANDLE'].to_s.strip.sub(/\A@/, '').sub(%r{\Ahttps?://bsky\.app/profile/}, '').downcase
BSKY_HANDLE.replace("#{BSKY_HANDLE}.bsky.social") unless BSKY_HANDLE.empty? || BSKY_HANDLE.include?('.') || BSKY_HANDLE.start_with?('did:')
BSKY_PASS = ENV['BSKY_APP_PASSWORD'].to_s.strip

def bsky_call(method, body, jwt = nil)
  uri = URI("https://bsky.social/xrpc/#{method}")
  headers = { 'Content-Type' => 'application/json' }
  headers['Authorization'] = "Bearer #{jwt}" if jwt
  res = Net::HTTP.post(uri, body.to_json, headers)
  j = JSON.parse(res.body)
  raise "Bluesky #{method}: #{j['message'] || res.code}" unless res.is_a?(Net::HTTPSuccess)
  j
end

def bsky_text(text, max = 300)
  chars = text.each_grapheme_cluster.to_a rescue text.chars
  chars.size <= max ? text : chars.first(max - 1).join.rstrip + '…'
end

# text must already contain url; the url becomes a clickable link and a preview card
def bsky_post(state, text, url, card_title, card_desc)
  return if BSKY_HANDLE.empty? || BSKY_PASS.empty?
  return unless CONFIG.fetch('bluesky', BOT_CONFIG.empty?) # the Bluesky account belongs to US News Now only
  return log("DRY-RUN bluesky:\n#{text}") if DRY
  text = bsky_text(text)
  begin
    s = bsky_call('com.atproto.server.createSession', identifier: BSKY_HANDLE, password: BSKY_PASS)
  rescue StandardError => e
    known = Net::HTTP.get_response(URI("https://bsky.social/xrpc/com.atproto.identity.resolveHandle?handle=#{URI.encode_www_form_component(BSKY_HANDLE)}")).is_a?(Net::HTTPSuccess)
    raise "#{e.message} (account name #{known ? 'found, so the app password is wrong' : 'NOT found: check BSKY_HANDLE'}, password length #{BSKY_PASS.size})"
  end
  record = { '$type' => 'app.bsky.feed.post', text: text, createdAt: Time.now.utc.strftime('%Y-%m-%dT%H:%M:%S.%LZ'), langs: ['en'],
             embed: { '$type' => 'app.bsky.embed.external',
                      external: { uri: url, title: card_title.to_s[0, 300], description: card_desc.to_s[0, 300] } } }
  if (start = text.b.index(url.b))
    record[:facets] = [{ index: { byteStart: start, byteEnd: start + url.bytesize },
                         features: [{ '$type' => 'app.bsky.richtext.facet#link', uri: url }] }]
  end
  bsky_call('com.atproto.repo.createRecord', { repo: s['did'], collection: 'app.bsky.feed.post', record: record }, s['accessJwt'])
  state['bsky_last'] = Time.now.to_i
  log 'mirrored to Bluesky'
rescue StandardError => e
  log "bluesky skipped: #{e.message}"
end

# ---------------------------------------------------------------- actions
def post_top(state, groups = nil)
  groups ||= clusters(fetch_all)
  g = groups.find { |c| !already_posted?(state, c) }
  return log('nothing new to post') unless g
  text, markup, cat, title, sum = story_message(g)
  # only BREAKING buzzes phones; 96 loud posts/day is the #1 reason people leave news channels
  msg = send_html(text, markup: markup, preview_url: g[:lead][:link], silent: !g[:breaking])
  state['posted'] << { 't' => Time.now.to_i, 'tokens' => g[:tokens].to_a, 'ents' => g[:ents].to_a,
                       'title' => title, 'link' => g[:lead][:link], 'msg_id' => msg['message_id'],
                       'score' => g[:score].round(2), 'cat' => cat, 'sources' => g[:sources].size,
                       # what the X / Instagram mirrors need to write their own posts later
                       'breaking' => !!g[:breaking], 'srcs' => g[:sources].first(4), 'sum' => sum,
                       'tags' => hashtags("#{g[:lead][:title]} #{g[:lead][:desc]}", cat) }
  state['seen_links'].concat(g[:items].map { |i| i[:link] })
  log "posted (#{g[:sources].size} sources, score #{g[:score].round(1)}): #{g[:lead][:title]}"
  big = g[:breaking] || g[:sources].size >= 3
  if big && Time.now.to_i - state['bsky_last'].to_i > 30 * 60
    url = "https://t.me/#{HANDLE}/#{msg['message_id']}"
    head = g[:breaking] ? '🚨 BREAKING: ' : '🇺🇸 '
    bsky_post(state, "#{head}#{bsky_text(g[:lead][:title], 160)}\n\nReported by #{g[:sources].to_a.first(4).join(', ')}.\nLive US news feed 👉 #{url}",
              url, g[:lead][:title], "US News Now on Telegram: key American stories every 5 minutes")
  end
end

def roundup(state, title, since_h, n, mirror: false)
  recent = state['posted'].select { |p| Time.now.to_i - p['t'] < since_h * 3600 }
  return log("roundup skipped: no stories yet") if recent.empty?
  top = recent.sort_by { |p| -p['score'].to_f }.first(n)
  lines = top.each_with_index.map do |p, i|
    link = p['msg_id'].to_i > 0 ? "https://t.me/#{HANDLE}/#{p['msg_id']}" : p['link']
    %(#{i + 1}. <a href="#{esc(link)}">#{esc(p['title'])}</a>)
  end
  text = "#{title}\n<i>#{long_date}</i>\n\n#{lines.join("\n\n")}\n\n" \
         "#{LABELS['forward']}\n👉 @#{esc(HANDLE)}"
  msg = send_html(text, markup: { inline_keyboard: [[{ text: LABELS['share_digest'], url: share_url(CONFIG['digest_share_text'] || "Today's top US stories in one post 🇺🇸") }]] })
  log 'sent roundup'
  return unless mirror
  url = "https://t.me/#{HANDLE}/#{msg['message_id']}"
  items = top.first(3).each_with_index.map { |p, i| "#{i + 1}. #{p['title']}" }
  intro = "🌆 Today in America — the stories that mattered:\n\n"
  outro = "\n\nFull digest 👉 #{url}"
  # drop the 3rd/2nd item if it doesn't fit in 300 characters instead of cutting the link off
  items.pop while items.size > 1 && (intro + items.join("\n") + outro).size > 300
  bsky_post(state, intro + items.join("\n") + outro, url, "Today in America — #{Time.now.strftime('%B %-d')}",
            'The top US stories of the day in one post. US News Now on Telegram.')
  x_digest(top, url, (CONFIG['x'] || {})['digest_intro'] || intro)
end

def poll(state)
  p = state['posted'].select { |x| Time.now.to_i - x['t'] < 24 * 3600 }.max_by { |x| x['score'].to_f }
  title = p && p['title'].size <= 240 ? p['title'] : nil
  pc = CONFIG['poll'] || {}
  question = title ? "#{pc['ask'] || 'How closely are you following this?'} — #{title}" : (pc['fallback_question'] || 'Which US news topic matters most to you this week?')
  options = title ? (pc['options'] || ['🔥 Very closely', '👀 Somewhat', '🤷 Not really', '🆕 First I hear of it']) :
                    (pc['fallback_options'] || ['🏛 Politics', '💵 Economy', '🛂 Immigration', '🌪 Weather & disasters'])
  tg('sendPoll', chat_id: CHANNEL, question: question, options: options.map { |o| { text: o } }, is_anonymous: true)
  log 'sent poll'
end

# weekly calendar of upcoming shows from config 'events': {weekday, hour, title, footer, days_ahead, list: [{name, start, end, place, note}]}
def events_post(state = nil)
  ev = CONFIG['events'] or return
  today = Date.today
  ahead = today + (ev['days_ahead'] || 75)
  rows = ev['list'].map { |e| e.merge('s' => Date.parse(e['start']), 'e' => Date.parse(e['end'])) }
                   .select { |e| e['e'] >= today && e['s'] <= ahead }.sort_by { |e| e['s'] }
  rows = ev['list'].map { |e| e.merge('s' => Date.parse(e['start']), 'e' => Date.parse(e['end'])) }
                   .select { |e| e['e'] >= today }.sort_by { |e| e['s'] }.first(3) if rows.empty?
  return log('events: nothing upcoming') if rows.empty?
  fmt = lambda do |d|
    LANG == 'ru' ? "#{d.day} #{RU_MONTHS[d.month - 1]}" : d.strftime('%b %-d')
  end
  lines = rows.map do |e|
    days = (e['s'] - today).to_i
    when_txt = if days <= 0 then "🟢 #{LABELS['happening_now']}"
               elsif days == 1 then "⏳ #{LABELS['tomorrow']}"
               else "⏳ #{format(LABELS['in_days'], days)}"
               end
    span = if e['s'].month != e['e'].month then "#{fmt.(e['s'])} – #{fmt.(e['e'])}"
           elsif LANG == 'ru' then "#{e['s'].day}–#{fmt.(e['e'])}"
           else "#{fmt.(e['s'])}–#{e['e'].day}"
           end
    "📍 <b>#{esc(e['name'])}</b>\n🗓 #{span} · #{esc(e['place'])} · #{when_txt}\n#{esc(e['note'])}"
  end
  text = "#{ev['title']}\n\n#{lines.join("\n\n")}\n\n#{ev['footer']}\n👉 @#{esc(HANDLE)}"
  send_html(text, markup: { inline_keyboard: [[{ text: LABELS['share'], url: share_url(ev['share_text'] || 'Upcoming defense shows') }]] })
  log "sent events calendar (#{rows.size} shows)"
end

def due?(state, key, hour)
  return false unless hour
  now = Time.now
  today = now.strftime('%Y-%m-%d')
  return false if state['done'][key] == today || now.hour != hour
  state['done'][key] = today
  true
end

def welcome_text
  return CONFIG['welcome'].join("\n").gsub('{handle}', HANDLE) if CONFIG['welcome']
  <<~TXT.strip
    🇺🇸 <b>Welcome to #{esc(CONFIG['channel_title'] || 'US News Now')}</b>

    The key American stories — and only the key ones — every 5 minutes.

    🚨 Breaking alerts when several major outlets report the same story
    🌅 <b>7 AM ET</b> — Morning Briefing
    🌆 <b>8 PM ET</b> — Today in America: top 7 stories
    📊 Daily reader poll

    Every post links to the original reporting (NPR, ABC, CBS, NBC, Fox, PBS, NYT, The Hill, Politico) — left, right and center, so you see where outlets agree.

    🔔 Turn on notifications so you never miss breaking news.
    📤 Share: https://t.me/#{HANDLE}
  TXT
end

def setup
  begin
    tg('setChatTitle', chat_id: CHANNEL, title: CONFIG['channel_title']) if CONFIG['channel_title']
  rescue StandardError => e
    log "title: #{e.message}"
  end
  begin
    tg('setChatDescription', chat_id: CHANNEL, description: CONFIG['channel_description'].to_s[0, 255])
  rescue StandardError => e
    log "description: #{e.message}"
  end
  msg = send_html(welcome_text, markup: { inline_keyboard: [[{ text: LABELS['share'], url: share_url(CONFIG['channel_share_text'] || 'Key US news every 5 minutes, no spam 🇺🇸') }]] })
  tg('pinChatMessage', chat_id: CHANNEL, message_id: msg['message_id'], disable_notification: true)
  log 'setup done: title, description, pinned welcome post (set the avatar manually: assets/avatar.png)'
end

def check
  me = tg('getMe', {})
  log "bot: @#{me['username']}"
  m = tg('getChatMember', chat_id: CHANNEL, user_id: me['id'])
  log "status in #{CHANNEL}: #{m['status']}, can_post=#{m['can_post_messages']}, can_edit=#{m['can_edit_messages']}, can_change_info=#{m['can_change_info']}"
end

# ---------------------------------------------------------------- main
BRIEF_TITLE = CONFIG['brief_title'] || '🌅 <b>MORNING BRIEFING</b> — what you missed overnight'
DIGEST_TITLE = CONFIG['digest_title'] || '🌆 <b>TODAY IN AMERICA</b> — the stories that mattered'
cmd = (ARGV - ['--dry-run']).first || 'tick'
lock = File.open(STATE_FILE.sub(/\.json\z/, '.lock'), File::CREAT | File::RDWR) # one lock per channel
exit 0 unless lock.flock(File::LOCK_EX | File::LOCK_NB)
state = load_state

begin
  case cmd
  when 'tick'
    last = state['posted'].map { |p| p['t'] }.max.to_i
    gap = (CONFIG['min_gap_minutes'] || 4) * 60
    if (CONFIG['quiet_hours'] || []).include?(Time.now.hour)
      log 'quiet hour, skipping story'
    elsif Time.now.to_i - last < gap
      # schedulers like GitHub Actions fire early/late: keep ~5 min between stories
      log "last story #{(Time.now.to_i - last) / 60} min ago, waiting"
    else
      post_top(state)
    end
    roundup(state, BRIEF_TITLE, 12, 6) if due?(state, 'brief', CONFIG['morning_brief_hour'])
    roundup(state, DIGEST_TITLE, 15, 7, mirror: true) if due?(state, 'digest', CONFIG['evening_digest_hour'])
    poll(state) if due?(state, 'poll', CONFIG['poll_hour'])
    events_post(state) if CONFIG['events'] && Time.now.wday == CONFIG['events']['weekday'] && due?(state, 'events', CONFIG['events']['hour'])
    social_tick(state)
  when 'social' then social_tick(state) # X + Instagram only
  when 'x-check' then x_check
  when 'ig-check' then ig_check
  when 'card' then card_preview(state)
  when 'post'   then post_top(state)
  when 'brief'  then roundup(state, BRIEF_TITLE, 12, 6)
  when 'digest' then roundup(state, DIGEST_TITLE, 15, 7, mirror: true)
  when 'poll'   then poll(state)
  when 'events' then events_post(state)
  when 'setup'  then setup
  when 'check'  then check
  # long-form posts written outside the bot (e.g. a market analysis): the file holds Telegram HTML, ≤ 4096 visible chars
  when 'article'
    path = ARGV[1] or abort 'usage: ruby usnews.rb article FILE.html [--dry-run]'
    text = File.read(path, encoding: 'UTF-8').strip
    visible = CGI.unescapeHTML(text.gsub(/<[^>]+>/, ''))
    abort "article too long: #{visible.size} visible chars (Telegram limit 4096)" if visible.size > 4096
    title = visible.lines.first.to_s.strip[0, 120]
    msg = send_html(text, markup: { inline_keyboard: [[{ text: LABELS['share'], url: share_url("#{CONFIG['share_prefix']} #{title}") }]] })
    (state['articles'] ||= []) << { 't' => Time.now.to_i, 'title' => title, 'msg_id' => msg['message_id'] }
    log "article posted: #{title}"
  # what the channel covered lately: rubric counts and the strongest stories (input for choosing an analysis topic)
  when 'trends'
    days = (ARGV[1] || 7).to_f
    recent = state['posted'].select { |p| p['t'] > Time.now.to_i - days * 86_400 }
    puts "#{recent.size} posts in the last #{days} days"
    recent.group_by { |p| p['cat'] }.sort_by { |_, v| -v.size }.each { |cat, v| puts format('%4d  %s', v.size, cat) }
    puts "\nstrongest stories:"
    recent.sort_by { |p| -p['score'].to_f }.first(25).each { |p| puts format('%5.1f  %-22s %s', p['score'].to_f, p['cat'], p['title']) }
    puts "\nprevious articles:"
    (state['articles'] || []).last(10).each { |a| puts "#{Time.at(a['t']).strftime('%d.%m')}  #{a['title']}" }
  when 'bsky-intro'
    abort 'BSKY_HANDLE / BSKY_APP_PASSWORD not set' if BSKY_HANDLE.empty? || BSKY_PASS.empty?
    url = "https://t.me/#{HANDLE}"
    bsky_post(state, "🇺🇸 Too much news, too little time?\n\nUS News Now posts only the key American stories, every 5 minutes, " \
                     "with links to NPR, ABC, CBS, Fox, NYT & more.\n🌅 7 AM briefing · 🌆 8 PM digest\n\nFollow here for the big ones, " \
                     "or get the full feed on Telegram 👉 #{url}",
              url, 'US News Now 🇺🇸 Breaking America', 'Key US news every 5 minutes on Telegram. Headlines + sources, zero spam.')
    abort 'Bluesky post failed, see the log above' unless state['bsky_last'].to_i > Time.now.to_i - 60
  when 'top'
    n = (ARGV[1] || 15).to_i
    clusters(fetch_all).first(n).each do |g|
      mark = already_posted?(state, g) ? '✓' : ' '
      puts format('%s %5.1f  %d src  %4.1fh  %s', mark, g[:score], g[:sources].size, g[:age_h], g[:lead][:title])
    end
  else
    abort 'usage: ruby usnews.rb tick|post|top|brief|digest|poll|setup|check|social|x-check|ig-check|card [--dry-run]'
  end
rescue StandardError => e
  log "ERROR #{e.class}: #{e.message}"
  exit 1
ensure
  save_state(state)
end
