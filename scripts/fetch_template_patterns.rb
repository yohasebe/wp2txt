# frozen_string_literal: true

# Learns how each Wikipedia edition displays its most used inline templates,
# and writes lib/wp2txt/data/template_patterns.json.
#
# Usage: bundle exec ruby scripts/fetch_template_patterns.rb [LANG ...]
#
# For each edition, the most transcluded templates (Special:MostLinkedTemplates)
# are called with marker arguments and rendered by the edition's own parser
# (action=parse). When the markers come back inside a short text, that text,
# with the markers turned into argument slots, is the template's pattern:
# {{Lang-de|ZQXA}} displayed as "ドイツ語: ZQXA" gives "ドイツ語: {1}".
# Templates whose first argument is a language code are called with each of
# a set of codes, since their label depends on it. Templates that compute
# their output (conversions, ages, coordinates) or build blocks (infoboxes,
# navigation boxes) do not return the markers as written and are left out.
# Every redirect to a learned template is recorded as another name for it.

require "net/http"
require "json"
require "nokogiri"
require "digest"
require "time"
require_relative "../lib/wp2txt/template_patterns"

LANGUAGES = %w[en ja de fr es it ru zh pt nl pl ar ko].freeze
CANDIDATES_PER_WIKI = 1500
PROBES_PER_REQUEST = 25
MAX_FIXED_TEXT = 80
USER_AGENT = "wp2txt-template-data/1.0 (https://github.com/yohasebe/wp2txt)"
SEPARATOR = "⁣@@%d@@⁣"
SEPARATOR_REGEX = /⁣@@(\d+)@@⁣/
OUTPUT = File.expand_path("../lib/wp2txt/data/template_patterns.json", __dir__)

# Markers stand for arguments; upper case survives templates that capitalize
MARKERS = { "1" => "ZQXA", "2" => "ZQXB", "3" => "ZQXC", "4" => "ZQXD" }.freeze
# Named arguments that commonly replace the text shown
LABEL_PARAMS = %w[label lt text].freeze
NUMBER_MARKER = "7351"
# A second number, to tell a number shown as written from a fixed one that matches by chance
NUMBER_CHECK = "4826"
# Language codes tried for templates whose first argument is one
CODES = %w[en de fr es it pt nl sv da no fi pl cs sk hu ro bg ru uk be sr hr sl el tr ar he fa ur hi bn ta
           sa zh ja ko vi th id ms la grc ang non got yi eo ga cy is et lv lt ka hy az kk mn].freeze

# The parser failed on a request (some templates break it with odd arguments)
class ProbeError < StandardError; end

def api_url(lang)
  URI("https://#{lang}.wikipedia.org/w/api.php")
end

def request(lang, params, post: false)
  uri = api_url(lang)
  params = params.merge(format: "json", formatversion: 2, maxlag: 5)
  # Up to about eight minutes in all, as the API is at times away for minutes
  8.times do |attempt|
    req = if post
            Net::HTTP::Post.new(uri).tap { |r| r.set_form_data(params) }
          else
            uri.query = URI.encode_www_form(params)
            Net::HTTP::Get.new(uri)
          end
    req["User-Agent"] = USER_AGENT
    res = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 30, read_timeout: 120) { |h| h.request(req) }
    if res.is_a?(Net::HTTPSuccess)
      body = JSON.parse(res.body)
      return body unless body["error"]
      raise ProbeError, "#{lang}: API error #{body['error']['code']}" unless body["error"]["code"] == "maxlag"
    end
    sleep(2**(attempt + 1))
  rescue Net::OpenTimeout, Net::ReadTimeout, SocketError, Errno::ECONNRESET, JSON::ParserError
    sleep(2**(attempt + 1))
  ensure
    sleep 1
  end
  raise "#{lang}: request failed after retries (#{params[:action]})"
end

# Names of the edition's namespaces other than the main one, aliases included
def namespace_names(lang)
  body = request(lang, { action: "query", meta: "siteinfo", siprop: "namespaces|namespacealiases" })
  names = (body.dig("query", "namespaces") || {}).values.flat_map { |ns| [ns["name"], ns["canonical"]] }
  names += (body.dig("query", "namespacealiases") || []).map { |a| a["alias"] }
  names.compact.reject(&:empty?).uniq
end

# Template names (without the namespace prefix), most transcluded first
def candidates(lang)
  names = []
  offset = 0
  while names.size < CANDIDATES_PER_WIKI
    body = request(lang, { action: "query", list: "querypage", qppage: "Mostlinkedtemplates", qplimit: 500,
                           qpoffset: offset })
    results = body.dig("query", "querypage", "results") || []
    break if results.empty?

    names.concat(results.select { |r| r["ns"] == 10 }.map { |r| r["title"].split(":", 2).last })
    offset = body.dig("continue", "qpoffset")
    break unless offset
  end
  names.first(CANDIDATES_PER_WIKI)
end

# Render calls with the edition's parser; one text (or nil on error) per call.
# A request the parser fails on is split until the failing call is alone.
def render(lang, calls)
  calls.each_slice(PROBES_PER_REQUEST).flat_map { |slice| render_slice(lang, slice) }
end

def render_slice(lang, slice)
  render_batch(lang, slice)
rescue ProbeError
  return [nil] if slice.size == 1

  half = slice.size / 2
  render_slice(lang, slice.first(half)) + render_slice(lang, slice.drop(half))
end

def render_batch(lang, slice)
  text = slice.each_with_index.map { |c, i| format(SEPARATOR, i) + c }.join + format(SEPARATOR, slice.size)
  body = request(lang, { action: "parse", prop: "text", contentmodel: "wikitext", disablelimitreport: 1,
                         title: "Wp2txt template probe", text: text }, post: true)
  html = body.dig("parse", "text").to_s
  pieces = html.split(SEPARATOR_REGEX)
  by_index = {}
  (1...pieces.size).step(2) { |k| by_index[pieces[k].to_i] = pieces[k + 1] }
  slice.each_index.map { |i| segment_text(by_index[i]) }
end

# The displayed text of one call: nil when it is an error or holds a block
# beside its text, and BLOCK when it is only blocks that show none of the
# arguments (a hatnote, a maintenance box). A block that shows an argument (a
# list, a centred line) holds written text, so it is nil as well
BLOCK = :block
BLOCK_ELEMENTS = "div, table, ul, ol, dl, blockquote, h1, h2, h3, h4, h5, h6"
ANY_MARKER = Regexp.union(*MARKERS.values.map { |m| /#{m}/i },
                          *[NUMBER_MARKER, NUMBER_CHECK].map { |n| /#{n[0]}\D?#{n[1..]}/ })

# A style declaring display: none, as the last display declaration holds
def hidden?(style)
  display = style.split(";").filter_map do |declaration|
    property, value = declaration.split(":", 2)
    value.to_s.strip if property.to_s.strip.casecmp?("display")
  end.last
  display.to_s.match?(/\Anone(\s*!important)?\z/i)
end

def segment_text(html)
  return nil if html.nil?

  doc = Nokogiri::HTML.fragment(html)
  # Hidden from readers (data for machines, such as a date in ISO form beside
  # the one shown), whatever element holds it
  doc.css("[style]").each { |node| node.remove if hidden?(node["style"]) }
  # Shown only in an edit preview, as the parse API is
  doc.css(".preview-warning").remove
  return nil if doc.css("[class]").any? { |node| node["class"].match?(/\b(error|scribunto-error)\b/) }
  blocks = doc.css(BLOCK_ELEMENTS)
  unless blocks.empty?
    return nil if doc.text.match?(ANY_MARKER)

    blocks.remove
    doc.css("style, script, link").remove
    return doc.text.strip.empty? ? BLOCK : nil
  end

  doc.css("style, script, sup.reference, .mw-editsection, link, .mw-empty-elt").remove
  # Editorial superscripts such as [*] or [1], linking to a note
  doc.css("sup").each { |sup| sup.remove if sup.text.strip.match?(/\A\[[^\]]{0,4}\]\z/) }
  doc.text.gsub(/[​-‏⁠-⁤﻿]/, "").gsub(/[[:space:]]+/, " ").strip
end

# Runs of decimal digits in any script, with how often each occurs
def digit_runs(text)
  Hash.new(0).merge(text.scan(/\p{Nd}+/).tally)
end

# The text with markers turned into argument slots, if it is a short inline
# text that shows at least one of them
def pattern_of(text, markers, name: nil, namespaces: @namespaces || [])
  return nil unless text.is_a?(String) && !text.empty?
  # Braces of the text itself would be read as slots
  return nil if text.match?(/[{}]/)

  pattern = text.dup
  found = false
  markers.each do |slot, marker|
    # A number may be shown with a group separator (7,351)
    regex = marker.match?(/\A\d+\z/) ? /#{marker[0]}[\s,.  ']?#{marker[1..]}/ : Regexp.new(marker)
    found ||= pattern.match?(regex)
    pattern = pattern.gsub(regex, "{#{slot}}")
  end
  return nil unless found
  # A marker changed on the way (lower-cased into an error, say): not passed through as written
  return nil if pattern.match?(/zqx[a-z]/i)

  fixed = pattern.gsub(/\{[^{}]+\}/, "")
  return nil if fixed.size > MAX_FIXED_TEXT
  # Digits neither given nor in the template's name are computed (a date of the
  # day the pattern was learned, an image size): the pattern would show them for
  # any argument. Those of the name ({{2e|voix}}: 2e voix) are written in the
  # call: each run of digits in the fixed text is one of the name's, as often
  return nil unless digit_runs(pattern.split(/\{[^{}]+\}/).join(" ")).all? { |run, n| digit_runs(name.to_s)[run] >= n }
  # Markup or styling shown as text means the call did not render as meant
  return nil if fixed.match?(MARKUP_TEXT) || pattern.match?(/\[\{[^{}]+\}/) || !balanced_brackets?(fixed)
  # A page name shown as text (a link to a template or file that is missing)
  return nil if namespaces.any? { |ns| pattern.include?("#{ns}:") }

  pattern
end

# Wiki markup, link syntax or CSS in a rendering: not a text the template means to show
MARKUP_TEXT = /\[\[|\]\]|[{}|;]|\bpx\b|-moz-|https?:/

# Square brackets in pairs, as in an annotation "[de]"; one left alone is a remnant
def balanced_brackets?(text)
  depth = 0
  text.each_char do |c|
    depth += 1 if c == "["
    depth -= 1 if c == "]"
    return false if depth.negative?
  end
  depth.zero?
end

# An empty pair of brackets where the call gave no value the template needs
EMPTY_BRACKETS = /\s*(?:（\s*）|\(\s*\)|\[\s*\]|「\s*」|【\s*】)/

def needs_value?(pattern)
  pattern.match?(EMPTY_BRACKETS)
end

def call(name, args)
  "{{#{name}|#{args.join('|')}}}"
end

def slots(numbers)
  numbers.to_h { |n| [n.to_s, MARKERS[n.to_s]] }
end

def learn(lang, names = nil)
  @namespaces = namespace_names(lang)
  names ||= candidates(lang)
  warn "#{lang}: #{names.size} candidates"
  learned = {}
  pending = []
  # Templates shown as blocks for every set of arguments tried. One that
  # showed nothing at all is not among them: it may show text for other
  # arguments, as a template showing its second argument only when the first is "yes"
  blank = []
  shows_nothing = ->(names, texts) { blank -= names.zip(texts).reject { |_, text| text == BLOCK }.map(&:first) }

  # Marker arguments only
  render(lang, names.map { |n| call(n, MARKERS.values_at("1", "2", "3")) }).zip(names).each do |text, name|
    p = pattern_of(text, slots(1..3), name: name)
    p && !needs_value?(p) ? learned[name] = { "p" => p } : pending << name
    blank << name if text == BLOCK
  end

  # Fewer arguments: some templates show other text when given one or two
  plain = learned.keys
  [1, 2].each do |count|
    texts = render(lang, plain.map { |n| call(n, MARKERS.values_at(*(1..count).map(&:to_s))) })
    plain.zip(texts).each do |name, text|
      p = pattern_of(text, slots(1..count), name: name)
      learned[name]["p#{count}"] = p if p && !needs_value?(p) && p != learned[name]["p"]
    end
  end

  # A language code in an argument: the label depends on it. An interlanguage
  # link takes it third, after the title and the label; others take it first
  # or second, with three arguments so a reading or a translation after the
  # text is kept, or two where a third is read as a romanization and fails
  # One not learned in a shape is tried in the next, as is one whose pattern
  # shows otherwise a call already seen (observed: name => [arguments, text])
  code_shapes = lambda do |names, observed = {}|
    [[4, 3], [3, 1], [3, 2], [2, 1], [2, 2]].each_with_object({}) do |(count, code_arg), found|
      rest = names - found.keys
      args = MARKERS.values_at(*(1..count).map(&:to_s))
      args[code_arg - 1] = "de"
      others = slots((1..count).to_a - [code_arg])
      texts = render(lang, rest.map { |n| call(n, args) })
      shows_nothing.(rest, texts)
      rest.zip(texts).each do |name, text|
        next unless (p = pattern_of(text, others, name: name)) && !needs_value?(p)

        d = learn_codes(lang, name, code_arg, count)
        found[name] = d if d && !contradicts?(d, *observed[name])
      end
    end
  end
  learned.merge!(code_shapes.(pending))
  pending -= learned.keys

  # A number first (units, figures), alone or with a second argument
  numeric = []
  [[NUMBER_MARKER], [NUMBER_MARKER, MARKERS["2"]]].each do |args|
    texts = render(lang, pending.map { |n| call(n, args) })
    shows_nothing.(pending, texts)
    found = pending.zip(texts).filter_map do |name, text|
      p = pattern_of(text, { "1" => NUMBER_MARKER, "2" => MARKERS["2"] }, name: name)
      [name, p] if p&.include?("{1}") && !needs_value?(p)
    end
    # The same pattern with another number, or the number was not the one given
    checks = render(lang, found.map { |name, _| call(name, [NUMBER_CHECK] + args.drop(1)) })
    found.zip(checks).each do |(name, p), text|
      learned[name] = { "p" => p, "n" => args.size } if pattern_of(text, { "1" => NUMBER_CHECK, "2" => MARKERS["2"] }, name: name) == p
    end
    numeric += pending & learned.keys
    pending -= learned.keys
  end
  learned.compact!

  # Templates that showed markers back but read an argument as a language
  # code: some show a localized error for a marker, unmarked. One that takes
  # a number shows an error for a code instead, so it is left as learned
  # One not learned again that way is tried in the other shapes
  failed = []
  observed = {}
  recheck_codes(lang, learned.except(*numeric), observed).each do |name, d|
    if d && !contradicts?(d, *observed[name])
      learned[name] = d
    else
      learned.delete(name)
      failed << name
    end
  end
  learned.merge!(code_shapes.(failed, observed))

  # An argument the pattern leaves out must change nothing either: a date
  # template that shows only the year would drop the rest of a date
  left_out_shown(lang, learned.reject { |name, d| numeric.include?(name) || d["p"].empty? }).each { |name| learned.delete(name) }

  learn_named(lang, learned.reject { |_, d| d["p"].empty? })
  learn_fallbacks(lang, learned.reject { |_, d| d["n"] })
  # Shown as nothing inline, so that no argument of theirs is taken for text
  (blank - learned.keys).each { |name| learned[name] = { "p" => "" } }

  warn "#{lang}: #{learned.size} patterns (#{learned.count { |_, d| d['p'].empty? }} showing nothing)"
  { "templates" => learned, "aliases" => aliases(lang, learned.keys) }
end

# Numbers that read as a date (year, month, day) and a fourth, one per
# argument, and others of the same kind
DATE_NUMBERS = %w[1987 11 23 29].freeze
OTHER_NUMBERS = %w[1986 10 22 28].freeze

# Templates whose text changes with an argument their pattern leaves out: the
# call of the shape the pattern was learned from, with numbers that read as a
# date, is made again with other numbers in those arguments only. The language
# code, if any, is "de" in both
# @return [Array<String>] their names
def left_out_shown(lang, learned)
  probes = learned.filter_map do |name, d|
    # The pattern the probe's code is shown with
    slots = (d.dig("by_code", "de") || d["p"]).scan(/\{(\d)\}/).flatten.map(&:to_i)
    count = d["n"] || [3, d["code_arg"].to_i, *slots].max
    left_out = (1..count).to_a - slots - [d["code_arg"]]
    next if left_out.empty?

    first = DATE_NUMBERS.first(count)
    first[d["code_arg"] - 1] = "de" if d["code_arg"]
    second = first.each_with_index.map { |value, i| left_out.include?(i + 1) ? OTHER_NUMBERS[i] : value }
    [name, first, second]
  end
  texts = render(lang, probes.flat_map { |name, first, second| [call(name, first), call(name, second)] })
  probes.each_with_index.filter_map do |(name, _, _), i|
    a, b = texts[2 * i, 2]
    name if a.is_a?(String) && b.is_a?(String) && a != b
  end
end

# Whether a definition shows a call seen otherwise than the parser did
def contradicts?(definition, args = nil, text = nil)
  return false unless args

  shown = Wp2txt::TemplatePatterns.render(definition, Wp2txt::TemplateArgs.parse(args))
  !shown.nil? && shown.gsub(/\s+/, " ").strip != text
end

# A template reads argument k as a language code when putting "de" there
# changes more than that argument's own place in the text. Such templates
# are learned again with every code tried, or left out when that fails.
# @return [Hash] the new definition (or nil) of each template that changed
def recheck_codes(lang, learned, observed = {})
  changed = {}
  [1, 2].each do |code_arg|
    plain = learned.reject { |n, d| d["code_arg"] || changed.key?(n) }
                   .select { |_, d| d["p"].include?("{#{code_arg}}") }.keys
    args = MARKERS.values_at("1", "2", "3")
    args[code_arg - 1] = "de"
    texts = render(lang, plain.map { |n| call(n, args) })
    plain.zip(texts).each do |name, text|
      # The text the pattern predicts for this call, compared as displayed
      expected = learned[name]["p"].gsub("{#{code_arg}}", "de").gsub(/\{(\d)\}/) { MARKERS[::Regexp.last_match(1)] }
      next unless text.is_a?(String) && !text.empty? && text != expected

      observed[name] = [args, text]
      changed[name] = learn_codes(lang, name, code_arg)
    end
  end
  changed
end

# Patterns of a template for each language code tried; the most common
# reading of the other arguments, without any label, for other codes
def learn_codes(lang, name, code_arg, count = 3)
  others = slots((1..count).to_a - [code_arg])
  calls = CODES.map do |code|
    args = MARKERS.values_at(*(1..count).map(&:to_s))
    args[code_arg - 1] = code
    call(name, args)
  end
  by_code = CODES.zip(render(lang, calls)).to_h { |code, text| [code, pattern_of(text, others, name: name)] }.compact
  by_code.reject! { |_, p| needs_value?(p) }
  return nil if by_code.empty?

  # Every code shown as written, as any other text would be: not read as a
  # code. Only when every code tried showed so, as one that failed may differ
  slot = "{#{code_arg}}"
  shown = by_code.filter_map do |code, p|
    as_written = /(?<![a-z])#{code}(?![a-z])/i
    p.sub(as_written, slot) if p.scan(as_written).size == 1
  end.tally.max_by { |_, n| n }&.first
  if shown && by_code.size == CODES.size && by_code.all? { |code, p| shown.sub(slot, code) == p }
    return { "p" => shown }
  end

  common = by_code.values.tally.max_by { |_, n| n }.first
  # The same text for every code, without the code: nothing tells that the
  # argument is a code and not text (a month after a year, say). Kept only as
  # a language code is written, before the text it marks, with every other
  # argument shown; and then only for calls with as many arguments as tried,
  # none named, as other shapes were not tried, and, where some codes showed
  # otherwise or not at all, only for the codes that showed so
  if by_code.values.uniq.size == 1 && !common.include?(slot)
    return nil unless others.keys.all? { |k| k.to_i > code_arg && common.include?("{#{k}}") }

    entry = { "code_arg" => code_arg, "p" => common, "n" => count }
    entry["codes"] = by_code.keys if by_code.size < CODES.size
    return entry
  end

  fallback = common.scan(/\{[^{}]+\}/).join(" ")
  entry = { "code_arg" => code_arg, "p" => by_code.values.uniq.size == 1 ? common : fallback }
  entry["by_code"] = by_code.reject { |_, p| p == entry["p"] } if by_code.values.uniq.size > 1
  entry
end

# The call a pattern was learned from: as many arguments as it was learned
# with, a number first for one learned from a number, "de" for a code
def base_args(definition)
  return [NUMBER_MARKER, MARKERS["2"]].first(definition["n"]) if definition["n"] && !definition["code_arg"]

  args = MARKERS.values_at(*(1..(definition["n"] || 3)).map(&:to_s))
  args[definition["code_arg"] - 1] = "de" if definition["code_arg"]
  args
end

# The markers of that call, by the argument they stand for
def base_markers(definition)
  return { "1" => NUMBER_MARKER, "2" => MARKERS["2"] }.first(definition["n"]).to_h if definition["n"] && !definition["code_arg"]

  slots((1..(definition["n"] || 3)).to_a - [definition["code_arg"]].compact)
end

# The text a pattern shows for the call it was learned from, with one
# argument given another value
def shown_with(pattern, markers, param, value)
  pattern.gsub(/\{([^{}]+)\}/) { ::Regexp.last_match(1) == param ? value : markers[::Regexp.last_match(1)] }
end

# Named arguments a template reads: those its source takes ({{{name|...}}})
# and those its TemplateData documents, by template
def parameter_names(lang, names)
  found = names.to_h { |name| [name, []] }
  names.each_slice(50) do |slice|
    titles = slice.map { |n| "Template:#{n}" }
    body = request(lang, { action: "query", prop: "revisions", rvprop: "content", rvslots: "main", redirects: 1,
                           titles: titles.join("|") }, post: true)
    back = requested_titles(body.fetch("query", {}), slice)
    (body.dig("query", "pages") || []).each do |page|
      params = source_params(page.dig("revisions", 0, "slots", "main", "content").to_s)
      back[page["title"]]&.each { |name| found[name].concat(params) }
    end
    body = request(lang, { action: "templatedata", redirects: 1, titles: titles.join("|") }, post: true)
    back = requested_titles(body, slice)
    pages = body["pages"] || {}
    (pages.is_a?(Hash) ? pages.values : pages).each do |page|
      params = (page["params"] || {}).flat_map { |param, spec| [param, *Array(spec["aliases"])] }
      back[page["title"]]&.each { |name| found[name].concat(params) }
    end
  end
  found.transform_values { |list| list.map(&:strip).uniq.reject { |param| param.empty? || param.match?(/\A\d+\z/) } }
end

# Template names by the title the API answered with, after it normalized and
# followed redirects: several, where names redirect to one template
def requested_titles(body, names)
  steps = (body["normalized"] || []) + (body["redirects"] || [])
  names.group_by do |name|
    title = "Template:#{name}"
    steps.each { |step| title = step["to"] if step["from"] == title }
    title
  end
end

def source_params(source)
  source = source.gsub(/<!--.*?-->/m, "").gsub(%r{<noinclude>.*?</noinclude>}m, "")
  source.scan(/\{\{\{\s*([^{}|\n]+?)\s*(?=\||\}\}\})/).flatten
end

NAMED_MARKER = "ZQXN"
# Values tried besides the marker, as a template may read a setting as on or off
FLAG_VALUES = %w[y no].freeze
# Other ways of writing off, tried where "no" turns an argument off
OFF_VALUES = %w[n NO No false 0 off].freeze
MAX_NAMES = 40
# One marker per named argument, for the calls that give them all at once
NAME_MARKERS = ("A".."Z").flat_map { |a| ["ZQXQ#{a}", "ZQXZ#{a}"] }.first(MAX_NAMES).freeze

# What each named argument does to the call a pattern was learned from, each
# given alone with a marker, "y" and "no":
# - ignores: the text is the same for all three
# - replaces: the marker is shown in place of an argument (as label= is)
# - with: the pattern of a call giving it alone, where the marker is shown as
#   written (and "y", or a number, in its place alike), or where the text
#   changes alike for all three, or for the marker and "y" while "no" changes
#   nothing; "no" and the other ways of writing off that change nothing so
#   are its values read as off (off)
# - shows: the marker is shown, alone or beside the others given at once
#   (with and without the positional arguments), as {{jpn|kana=...|rm=...}}
#   shows rm; one shown so changes something after all
# A name not tried, or not told, is in none of them
def learn_named(lang, learned)
  names = parameter_names(lang, learned.keys)
  tried = learned.to_h do |name, d|
    known = d.fetch("replaces", {}).keys
    [name, (LABEL_PARAMS + names[name]).uniq.reject { |param| known.include?(param) }.first(MAX_NAMES)]
  end
  values = [NAMED_MARKER, *FLAG_VALUES]
  probes = tried.flat_map { |name, params| params.product(values).map { |param, value| [name, param, value] } }
  bases = learned.keys.zip(render(lang, learned.map { |name, d| call(name, base_args(d)) })).to_h
  texts = render(lang, probes.map { |name, param, value| call(name, base_args(learned[name]) + ["#{param}=#{value}"]) })
  results = Hash.new { |h, k| h[k] = Hash.new { |hh, kk| hh[kk] = {} } }
  probes.zip(texts).each { |(name, param, value), text| results[name][param][value] = text }

  typed = [] # shown, but "y" did not show in its place: tried again with a number
  off = []   # "no" changes nothing: tried with the other ways of writing off
  results.each do |name, by_param|
    d = learned[name]
    base = bases[name]
    next unless base.is_a?(String) && !base.empty?

    markers = base_markers(d)
    by_param.each do |param, texts_of|
      marked, yes, no = texts_of.values_at(*values)
      if [marked, yes, no].all?(base)
        (d["ignores"] ||= []) << param
      elsif marked.is_a?(String) && marked.include?(NAMED_MARKER)
        (d["shows"] ||= []) << param
        # Shown where an argument's marker was, the rest of the text as it was
        slot = markers.find do |_, marker|
          base.scan(marker).size == 1 && marked == base.sub(marker, NAMED_MARKER) && yes == base.sub(marker, "y")
        end&.first
        if slot && (d.dig("by_code", "de") || d["p"]).include?("{#{slot}}")
          d["replaces"] = (d["replaces"] || {}).merge(param => slot)
          next
        end

        p = pattern_of(marked, markers.merge(param => NAMED_MARKER), name: name)
        next unless p&.include?("{#{param}}") && !needs_value?(p)

        yes == shown_with(p, markers, param, "y") ? learn_shown(d, param, p) : typed << [name, param, p]
      elsif marked.is_a?(String) && yes == marked && !d["by_code"] && (p = pattern_of(marked, markers, name: name)) &&
            !needs_value?(p) && [marked, base].include?(no)
        (d["with"] ||= {})[param] = p
        off << [name, param] if no == base
      end
    end
  end

  render(lang, typed.map { |name, param, _| call(name, base_args(learned[name]) + ["#{param}=#{NUMBER_CHECK}"]) })
    .zip(typed).each do |text, (name, param, p)|
    learn_shown(learned[name], param, p) if text == shown_with(p, base_markers(learned[name]), param, NUMBER_CHECK)
  end
  off.each { |name, param| (learned[name]["off"] ||= {})[param] = ["no"] }
  off_probes = off.product(OFF_VALUES)
  render(lang, off_probes.map { |(name, param), value| call(name, base_args(learned[name]) + ["#{param}=#{value}"]) })
    .zip(off_probes).each do |text, ((name, param), value)|
    learned[name]["off"][param] << value if text == bases[name]
  end

  learn_shown_together(lang, learned, tried)
  learned.each_value do |d|
    d["ignores"] -= d["shows"] if d["ignores"] && d["shows"]
    d.delete("ignores") if d["ignores"]&.empty?
  end
end

# A named argument shown as written: in place of an argument, so it combines
# with the pattern for any code, or with a pattern of its own
def learn_shown(definition, param, pattern)
  base = definition.dig("by_code", "de") || definition["p"]
  slot = base.scan(/\{([^{}]+)\}/).flatten.find { |s| base.sub("{#{s}}", "{#{param}}") == pattern }
  if slot
    definition["replaces"] = (definition["replaces"] || {}).merge(param => slot)
  elsif !definition["by_code"]
    (definition["with"] ||= {})[param] = pattern
  end
end

# Names shown only beside others, or only where an argument they stand in for
# is not given: all the names tried at once, with and without the positional
# arguments. Where those fail (one takes only an identifier), the names that
# changed nothing are given one by one, without the positional arguments
def learn_shown_together(lang, learned, tried)
  together = learned.keys.select { |name| learned[name]["shows"] || learned[name]["ignores"] }
  given = ->(params) { params.each_with_index.map { |param, i| "#{param}=#{NAME_MARKERS[i]}" } }
  calls = together.flat_map do |name|
    [call(name, base_args(learned[name]) + given.(tried[name])), "{{#{name}|#{given.(tried[name]).join('|')}}}"]
  end
  failed = []
  render(lang, calls).each_slice(2).zip(together).each do |texts, name|
    failed << name unless texts.all? { |text| text.is_a?(String) }
    texts.grep(String).each do |text|
      tried[name].each_with_index { |param, i| (learned[name]["shows"] ||= []) << param if text.include?(NAME_MARKERS[i]) }
    end
  end
  single = failed.flat_map { |name| (learned[name]["ignores"] || []).map { |param| [name, param] } }
  render(lang, single.map { |name, param| "{{#{name}|#{param}=#{NAME_MARKERS[0]}}}" }).zip(single).each do |text, (name, param)|
    (learned[name]["shows"] ||= []) << param if text.is_a?(String) && text.include?(NAME_MARKERS[0])
  end
  together.each { |name| learned[name]["shows"]&.uniq! }
end

# An argument left empty that the template fills from another one, as
# {{Iw|Title||de|Titel}} shows "Title" where a label would go
def learn_fallbacks(lang, learned)
  probes = learned.flat_map do |name, d|
    base = d["by_code"]&.dig("de") || d["p"]
    base.scan(/\{(\d)\}/).flatten.uniq.map { |slot| [name, slot, base] }
  end
  calls = probes.map do |name, slot, _|
    args = MARKERS.values_at("1", "2", "3")
    args[learned[name]["code_arg"] - 1] = "de" if learned[name]["code_arg"]
    args[slot.to_i - 1] = ""
    call(name, args)
  end
  render(lang, calls).zip(probes).each do |text, (name, slot, base)|
    next unless text.is_a?(String)

    shown = ->(pattern) { pattern.gsub(/\{(\d)\}/) { MARKERS[::Regexp.last_match(1)] } }
    other = (MARKERS.keys - [slot]).find { |k| text == shown.(base.sub("{#{slot}}", "{#{k}}")) }
    learned[name]["fallback"] = (learned[name]["fallback"] || {}).merge(slot => other) if other
  end
end

# Other names (redirects) of the learned templates
def aliases(lang, names)
  map = {}
  names.each_slice(50) do |slice|
    continuation = {}
    loop do
      body = request(lang, { action: "query", prop: "redirects", rdnamespace: 10, rdlimit: "max",
                             titles: slice.map { |n| "Template:#{n}" }.join("|") }.merge(continuation))
      (body.dig("query", "pages") || []).each do |page|
        target = page["title"].split(":", 2).last
        (page["redirects"] || []).each { |r| map[r["title"].split(":", 2).last] = target }
      end
      break unless body["continue"]

      continuation = body["continue"].transform_keys(&:to_sym)
    end
  end
  map
end

def save(wikis)
  wikis = wikis.sort.to_h
  # A name that redirects to a template not learned has nothing to point to
  wikis.each_value { |w| w["aliases"] = (w["aliases"] || {}).select { |_, target| w["templates"].key?(target) } }
  data = {
    "meta" => {
      "generated_at" => Time.now.utc.iso8601,
      "source" => "MediaWiki action=parse on each edition's most transcluded templates (Special:MostLinkedTemplates)",
      "candidates_per_wiki" => CANDIDATES_PER_WIKI,
      "digest" => Digest::SHA256.hexdigest(JSON.generate(wikis))
    },
    "wikis" => wikis
  }
  File.write(OUTPUT, JSON.pretty_generate(data) + "\n")
  puts "Wrote #{OUTPUT} (#{wikis.sum { |_, w| w['templates'].size }} templates in #{wikis.size} editions)"
end

# Each edition is saved as soon as it is learned
langs = ARGV.empty? ? LANGUAGES : ARGV
wikis = File.exist?(OUTPUT) ? JSON.parse(File.read(OUTPUT))["wikis"] : {}
langs.each do |lang|
  wikis[lang] = learn(lang)
  save(wikis)
end
