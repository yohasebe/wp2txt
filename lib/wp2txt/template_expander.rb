# frozen_string_literal: true

require_relative "template_args"
require_relative "template_patterns"

module Wp2txt
  # Expands common MediaWiki templates to their text representation
  # Handles date templates, convert templates, and other common patterns
  class TemplateExpander
    MONTH_NAMES = %w[
      January February March April May June
      July August September October November December
    ].freeze

    # Words {{convert}} takes between the values of a range (5|-|10, 16|to|17)
    CONVERT_RANGE_WORDS = {
      "-" => "–", "–" => "–", "to" => "to", "to(-)" => "to", "and" => "and", "and(-)" => "and",
      "or" => "or", "x" => "×", "by" => "by", "+/-" => "±", "±" => "±", "+" => "+", "~" => "~"
    }.freeze

    # Unit display names
    UNIT_DISPLAY = {
      "km" => "km",
      "mi" => "mi",
      "m" => "m",
      "ft" => "ft",
      "cm" => "cm",
      "in" => "in",
      "mm" => "mm",
      "yd" => "yd",
      "kg" => "kg",
      "lb" => "lb",
      "g" => "g",
      "oz" => "oz",
      "t" => "t",
      "C" => "°C",
      "°C" => "°C",
      "F" => "°F",
      "°F" => "°F",
      "km2" => "km²",
      "sqmi" => "sq mi",
      "ha" => "ha",
      "acre" => "acres",
      "m2" => "m²",
      "sqft" => "sq ft",
      "km/h" => "km/h",
      "mph" => "mph",
      "m/s" => "m/s",
      "l" => "L",
      "gal" => "gal",
      "ml" => "mL",
      "floz" => "fl oz"
    }.freeze

    # @param reference_date [Time, nil] "now" for templates that count from
    #   today (ages): the dump's date, so a dump always gives the same text
    # @param lang [String, nil] the wiki's language code
    # @param literal_equals [String, nil] put in place of "=" in what a
    #   template shows, so that a template around it does not take it for
    #   the start of an argument's value (changed back by the caller)
    def initialize(reference_date: nil, preserve_unknown: false, lang: nil, literal_equals: nil)
      @reference_date = reference_date || Time.now
      @preserve_unknown = preserve_unknown
      @lang = lang&.to_s
      @literal_equals = literal_equals
    end

    # Main expansion method
    def expand(text)
      return text if text.nil? || text.empty?

      # Early exit: no templates to expand
      return text unless text.include?("{{")

      result = text.dup

      # Process templates from innermost to outermost
      max_iterations = 10
      iteration = 0

      while result.include?("{{") && iteration < max_iterations
        previous = result.dup
        result = expand_templates_single_pass(result)
        break if result == previous
        iteration += 1
      end

      result
    end

    private

    def expand_templates_single_pass(text)
      result = +""
      pos = 0

      while pos < text.length
        start_idx = text.index("{{", pos)

        if start_idx.nil?
          result << text[pos..]
          break
        end

        # Add text before template
        result << text[pos...start_idx]

        # Find matching }}
        end_idx = find_template_end(text, start_idx + 2)

        if end_idx.nil?
          # No matching }}, treat as plain text
          result << text[start_idx..]
          break
        end

        template_content = text[(start_idx + 2)...end_idx]
        expanded = expand_single_template(template_content)
        # A template left for later stages keeps its own syntax
        expanded = TemplateArgs.literal_equals(expanded, @literal_equals) unless expanded == "{{#{template_content}}}"
        result << expanded

        pos = end_idx + 2
      end

      result
    end

    def find_template_end(text, start_pos)
      depth = 1
      pos = start_pos

      while pos < text.length - 1
        if text[pos, 2] == "{{"
          depth += 1
          pos += 2
        elsif text[pos, 2] == "}}"
          depth -= 1
          return pos if depth == 0
          pos += 2
        else
          pos += 1
        end
      end

      nil
    end

    # Templates whose rendering the text-cleaning stage defines (see
    # Wp2txt#correct_inline_template), keyed by normalized name. Limited to
    # kinds whose output does not depend on marker settings.
    def rendered_by_cleaner?(template_name)
      @rendered_by_cleaner ||= [Wp2txt::RUBY_TEXT_TEMPLATES, Wp2txt::INTERWIKI_LINK_TEMPLATES]
                               .flatten.to_set { |name| name.to_s.tr("_", " ").strip.downcase }
      @rendered_by_cleaner.include?(template_name.tr("_", " "))
    end

    def removed_by_rule?(content)
      Wp2txt::CITATION_TEMPLATE_REGEX.match?(content) || Wp2txt::REMOVE_TEMPLATES_REGEX.match?(content)
    end

    # A template shown as a block marker ([INFOBOX], [REFERENCES]) that shows
    # no text of its own is left to the markers
    def left_to_marker?(name, definition)
      return false unless definition["p"].to_s.empty?

      @block_marker_templates ||= Wp2txt::BLOCK_MARKERS.flat_map { |type| Wp2txt::MARKER_PATTERNS.dig(type, :templates) || [] }
      @block_marker_templates.any? { |regex| regex.match?("{{#{name.strip}") }
    end

    def text_renderer
      @text_renderer ||= Object.new.extend(Wp2txt)
    end

    def expand_single_template(content)
      parts = split_template_parts(content)
      return "" if parts[0].strip.empty?

      # The edition's own way of showing the template, where it is known;
      # citations and templates removed by rule stay removed. Templates in
      # the arguments are expanded first, once the arguments are split, as
      # the pattern may depend on their values (a language code)
      if @lang && (definition = TemplatePatterns.lookup(@lang, parts[0])) && !removed_by_rule?(content) &&
         !left_to_marker?(parts[0], definition)
        args = parts[1..].map { |part| part.include?("{{") ? expand(part) : part }
        text = TemplatePatterns.render(definition, TemplateArgs.parse(args))
        return text if text

        # The arguments as expanded, for the rules below and for the cleaner
        parts = [parts[0], *args]
        content = parts.join("|")
      end

      template_name = parts[0].strip.downcase
      params = parse_template_params(parts[1..])

      case template_name
      # Date templates
      when "birth date", "birthdate"
        format_date(params, style: :mdy)
      when "birth date and age", "birthdate and age"
        format_date_with_age(params, style: :mdy, age_label: "age")
      when "death date", "deathdate"
        format_date(params, style: :mdy)
      when "death date and age", "deathdate and age"
        format_death_date_with_age(params)
      when "start date", "startdate"
        format_date(params, style: :mdy)
      when "end date", "enddate"
        format_date(params, style: :mdy)
      when "date"
        format_simple_date(params)

      # Age templates
      when "age"
        calculate_age(params)
      when "age in years"
        calculate_age_between_dates(params)
      when "age in days"
        calculate_days_between(params)
      when "age in years and days"
        calculate_age_years_and_days(params)
      when "time ago"
        format_time_ago(params)

      # Convert template
      when "convert", "cvt"
        expand_convert(params)

      # Common templates
      when "circa", "c."
        expand_circa(params)
      when "floruit", "fl."
        expand_floruit(params)
      when "reign", "r."
        expand_reign(params)
      when "marriage", "married"
        expand_marriage(params)
      when "played years"
        expand_year_range(params)

      # Coordinate template
      when "coord", "coordinate", "coordinates"
        expand_coord(params)

      # Language templates
      when "lang"
        expand_lang(params)
      when "transl"
        expand_transl(params)
      when "nihongo"
        expand_nihongo(params)

      # Formatting templates (pass through text)
      when "nowrap", "nobr"
        params[:positional][0] || ""
      when "small", "smaller"
        params[:positional][0] || ""
      when "em", "bold", "strong"
        params[:positional][0] || ""
      when "abbr", "abbrlink"
        params[:positional][0] || ""
      when "blockquote", "quote", "cquote", "quotation"
        expand_blockquote(params)
      when "frac", "fraction", "sfrac"
        expand_fraction(params)
      when "sub", "sup"
        params[:positional][0] || ""
      when "wikt", "wiktionary"
        params[:positional][1] || params[:positional][0] || ""
      when "sic"
        "[sic]"
      when "as of"
        expand_as_of(params)
      when "age", "birth year and age", "death year and age"
        calculate_age(params)

      else
        # Handle lang-xx templates (e.g., lang-fr, lang-de, lang-ja)
        if template_name.start_with?("lang-")
          expand_lang_xx(template_name, params)
        elsif rendered_by_cleaner?(template_name)
          # These carry words the article needs (a reading, a link's display
          # text). Deleting them dropped those words; leaving the raw template
          # for later confused links that contain it (an image caption with a
          # "|" inside). Render them now, with the cleaner's own rules.
          text_renderer.correct_inline_template("{{#{expand(content)}}}").tr(Wp2txt::LITERAL_EQUALS, @literal_equals || "=")
        else
          @preserve_unknown ? "{{#{content}}}" : ""
        end
      end
    end

    # The name and the arguments, split at pipes outside {{...}} and [[...]];
    # an empty last argument ({{x|a|}}) is an argument given
    def split_template_parts(content)
      parts = []
      current = +""
      depth = 0
      i = 0

      while i < content.length
        pair = content[i, 2]
        if pair == "{{" || pair == "[["
          depth += 1
          current << pair
          i += 2
        elsif pair == "}}" || pair == "]]"
          depth -= 1
          current << pair
          i += 2
        else
          c = content[i]
          if c == "|" && depth <= 0
            parts << current
            current = +""
          else
            current << c
          end
          i += 1
        end
      end

      parts << current
    end

    def parse_template_params(parts)
      TemplateArgs.parse(parts).to_params
    end

    # Date formatting methods

    def format_date(params, style: :mdy)
      pos = params[:positional]
      return "" if pos.empty?
      return written_date(pos) if written_date(pos)

      year = pos[0].to_i
      month = pos[1]&.to_i
      day = pos[2]&.to_i

      # Check for df=yes (day first)
      use_dmy = params["df"] == "yes" || params["df"] == "y"

      format_date_parts(year, month, day, use_dmy ? :dmy : style)
    end

    def format_date_parts(year, month, day, style)
      return year.to_s unless month && month > 0

      month_name = MONTH_NAMES[month - 1]
      return "#{month_name} #{year}" unless day && day > 0

      case style
      when :dmy
        "#{day} #{month_name} #{year}"
      else # :mdy
        "#{month_name} #{day}, #{year}"
      end
    end

    # A date written other than in numbers (a month name, the whole date in one
    # argument) is kept as written, as its parts cannot be read as numbers
    # @return [String, nil] nil when the date is in numbers
    def written_date(pos)
      parts = pos.first(3).map { |v| v.to_s.strip }.reject(&:empty?)
      parts.join(" ") unless parts.all? { |v| v.match?(/\A\d+\z/) }
    end

    def format_simple_date(params)
      pos = params[:positional]
      return "" if pos.empty?
      return written_date(pos) if written_date(pos)

      year = pos[0].to_i
      month = pos[1]&.to_i
      day = pos[2]&.to_i

      format_date_parts(year, month, day, :mdy)
    end

    def format_date_with_age(params, style: :mdy, age_label: "age")
      pos = params[:positional]
      return "" if pos.empty?
      return written_date(pos) if written_date(pos)

      year = pos[0].to_i
      month = pos[1]&.to_i || 1
      day = pos[2]&.to_i || 1

      use_dmy = params["df"] == "yes" || params["df"] == "y"

      date_str = format_date_parts(year, month, day, use_dmy ? :dmy : style)
      age = calculate_age_from_parts(year, month, day, @reference_date)

      "#{date_str} (#{age_label} #{age})"
    end

    def format_death_date_with_age(params)
      pos = params[:positional]
      return written_date(pos) if written_date(pos)
      return "" if pos.length < 6

      death_year = pos[0].to_i
      death_month = normalize_month(pos[1].to_i)
      death_day = normalize_day(pos[2].to_i)
      birth_year = pos[3].to_i
      birth_month = normalize_month(pos[4].to_i)
      birth_day = normalize_day(pos[5].to_i)

      use_dmy = params["df"] == "yes" || params["df"] == "y"

      date_str = format_date_parts(death_year, death_month, death_day, use_dmy ? :dmy : :mdy)
      death_date = Time.new(death_year, death_month, death_day)
      age = calculate_age_from_parts(birth_year, birth_month, birth_day, death_date)

      age ? "#{date_str} (aged #{age})" : date_str
    rescue ArgumentError
      format_date_parts(death_year, death_month, death_day, use_dmy ? :dmy : :mdy)
    end

    # Age calculation methods

    def calculate_age(params)
      pos = params[:positional]
      return "" if pos.empty?

      year = pos[0].to_i
      month = pos[1]&.to_i || 1
      day = pos[2]&.to_i || 1

      calculate_age_from_parts(year, month, day, @reference_date).to_s
    end

    def calculate_age_from_parts(year, month, day, reference)
      # Validate date components
      return nil unless year.is_a?(Integer) && year > 0 && year <= 9999
      month = 1 if month.nil? || month < 1 || month > 12
      day = 1 if day.nil? || day < 1 || day > 31

      birth = Time.new(year, month, day)
      age = reference.year - birth.year

      # Adjust if birthday hasn't occurred yet this year
      if reference.month < birth.month ||
         (reference.month == birth.month && reference.day < birth.day)
        age -= 1
      end

      age
    rescue ArgumentError
      # Invalid date (e.g., Feb 30)
      nil
    end

    def calculate_age_between_dates(params)
      pos = params[:positional]
      return "" if pos.length < 6

      birth_year = pos[0].to_i
      birth_month = normalize_month(pos[1].to_i)
      birth_day = normalize_day(pos[2].to_i)
      end_year = pos[3].to_i
      end_month = normalize_month(pos[4].to_i)
      end_day = normalize_day(pos[5].to_i)

      end_date = Time.new(end_year, end_month, end_day)
      age = calculate_age_from_parts(birth_year, birth_month, birth_day, end_date)
      age ? age.to_s : ""
    rescue ArgumentError
      ""
    end

    def calculate_days_between(params)
      pos = params[:positional]
      return "" if pos.length < 6

      start_date = Time.new(pos[0].to_i, normalize_month(pos[1].to_i), normalize_day(pos[2].to_i))
      end_date = Time.new(pos[3].to_i, normalize_month(pos[4].to_i), normalize_day(pos[5].to_i))

      ((end_date - start_date) / 86400).to_i.to_s
    rescue ArgumentError
      ""
    end

    def normalize_month(month)
      return 1 if month < 1 || month > 12
      month
    end

    def normalize_day(day)
      return 1 if day < 1 || day > 31
      day
    end

    def calculate_age_years_and_days(params)
      pos = params[:positional]
      return "" if pos.length < 6

      birth_year = pos[0].to_i
      birth_month = normalize_month(pos[1].to_i)
      birth_day = normalize_day(pos[2].to_i)
      end_year = pos[3].to_i
      end_month = normalize_month(pos[4].to_i)
      end_day = normalize_day(pos[5].to_i)

      birth_date = Time.new(birth_year, birth_month, birth_day)
      end_date = Time.new(end_year, end_month, end_day)

      years = calculate_age_from_parts(birth_year, birth_month, birth_day, end_date)
      return "" unless years

      # Calculate days since last birthday
      last_birthday = Time.new(end_year, birth_month, birth_day)
      last_birthday = Time.new(end_year - 1, birth_month, birth_day) if last_birthday > end_date
      days = ((end_date - last_birthday) / 86400).to_i

      "#{years} years, #{days} days"
    rescue ArgumentError
      ""
    end

    def format_time_ago(params)
      pos = params[:positional]
      return "" if pos.empty?

      year = pos[0].to_i
      month = normalize_month(pos[1]&.to_i || 1)
      day = normalize_day(pos[2]&.to_i || 1)

      target = Time.new(year, month, day)
      diff_days = ((@reference_date - target) / 86400).to_i

      if diff_days < 30
        "#{diff_days} days ago"
      elsif diff_days < 365
        months = (diff_days / 30.0).round
        "#{months} months ago"
      else
        years = (diff_days / 365.0).round
        "#{years} years ago"
      end
    rescue ArgumentError
      ""
    end

    # Convert template

    # {{convert}}: the values and the unit as written. The converted figures
    # are computed by the template, and not reproduced.
    def expand_convert(params)
      pos = params[:positional].map(&:strip)
      return "" if pos.empty?

      parts = [pos[0]]
      i = 1
      while (word = CONVERT_RANGE_WORDS[pos[i]]) && !pos[i + 1].to_s.empty?
        parts << word << pos[i + 1]
        i += 2
      end
      text = parts.join(" ").gsub(" – ", "–")
      unit = pos[i].to_s
      unit.empty? ? text : "#{text} #{UNIT_DISPLAY[normalize_unit(unit)] || unit}"
    end

    def normalize_unit(unit)
      # Remove common variations
      unit.gsub(/\s+/, "")
    end

    # Common template expansions

    def expand_circa(params)
      pos = params[:positional]
      return "" if pos.empty?

      if pos.length >= 2
        "c. #{pos[0]} – c. #{pos[1]}"
      else
        "c. #{pos[0]}"
      end
    end

    def expand_floruit(params)
      pos = params[:positional]
      return "" if pos.empty?

      if pos.length >= 2
        "fl. #{pos[0]}–#{pos[1]}"
      else
        "fl. #{pos[0]}"
      end
    end

    def expand_reign(params)
      pos = params[:positional]
      return "" if pos.length < 2

      "r. #{pos[0]}–#{pos[1]}"
    end

    def expand_marriage(params)
      pos = params[:positional]
      return "" if pos.empty?

      name = pos[0]
      start_year = pos[1]
      end_year = pos[2]

      reason = params["reason"]&.downcase

      if end_year && !end_year.empty?
        end_abbr = case reason
                   when "widowed", "wid" then "wid."
                   when "died", "d" then "d."
                   else "div."
                   end
        "#{name} (m. #{start_year}; #{end_abbr} #{end_year})"
      elsif start_year
        "#{name} (m. #{start_year})"
      else
        name.to_s
      end
    end

    def expand_year_range(params)
      pos = params[:positional]
      return "" if pos.length < 2

      "#{pos[0]}–#{pos[1]}"
    end

    # Coordinate template expansion
    def expand_coord(params)
      pos = params[:positional]
      return "" if pos.empty?

      # Handle different formats:
      # {{coord|lat|lon}} - decimal
      # {{coord|lat|N/S|lon|E/W}} - decimal with direction
      # {{coord|d|m|s|N/S|d|m|s|E/W}} - DMS

      case pos.length
      when 2
        # Simple lat/lon decimal
        "#{pos[0]}°, #{pos[1]}°"
      when 4
        # lat|N/S|lon|E/W
        if pos[1] =~ /[NS]/i && pos[3] =~ /[EW]/i
          "#{pos[0]}° #{pos[1].upcase}, #{pos[2]}° #{pos[3].upcase}"
        else
          # d|m|N/S|d|m|E/W (no seconds)
          "#{pos[0]}°#{pos[1]}′ #{pos[2].upcase}, #{pos[3]}°#{pos[4]}′ #{pos[5].upcase}" rescue pos.join(", ")
        end
      when 6
        # d|m|N/S|d|m|E/W
        "#{pos[0]}°#{pos[1]}′ #{pos[2].upcase}, #{pos[3]}°#{pos[4]}′ #{pos[5].upcase}"
      when 8
        # d|m|s|N/S|d|m|s|E/W (full DMS)
        "#{pos[0]}°#{pos[1]}′#{pos[2]}″ #{pos[3].upcase}, #{pos[4]}°#{pos[5]}′#{pos[6]}″ #{pos[7].upcase}"
      else
        # Fallback: join with commas
        pos.reject { |p| p =~ /display|format|type|name/i }.join(", ")
      end
    end

    # Language code to name mapping
    LANGUAGE_NAMES = {
      "aa" => "Afar", "ab" => "Abkhazian", "af" => "Afrikaans", "am" => "Amharic",
      "ar" => "Arabic", "as" => "Assamese", "az" => "Azerbaijani", "ba" => "Bashkir",
      "be" => "Belarusian", "bg" => "Bulgarian", "bn" => "Bengali", "bo" => "Tibetan",
      "br" => "Breton", "ca" => "Catalan", "cs" => "Czech", "cy" => "Welsh",
      "da" => "Danish", "de" => "German", "dv" => "Divehi", "dz" => "Dzongkha",
      "el" => "Greek", "en" => "English", "eo" => "Esperanto", "es" => "Spanish",
      "et" => "Estonian", "eu" => "Basque", "fa" => "Persian", "fi" => "Finnish",
      "fj" => "Fijian", "fo" => "Faroese", "fr" => "French", "fy" => "Frisian",
      "ga" => "Irish", "gd" => "Scottish Gaelic", "gl" => "Galician", "gn" => "Guarani",
      "gu" => "Gujarati", "ha" => "Hausa", "he" => "Hebrew", "hi" => "Hindi",
      "hr" => "Croatian", "hu" => "Hungarian", "hy" => "Armenian", "id" => "Indonesian",
      "is" => "Icelandic", "it" => "Italian", "ja" => "Japanese", "jv" => "Javanese",
      "ka" => "Georgian", "kk" => "Kazakh", "km" => "Khmer", "kn" => "Kannada",
      "ko" => "Korean", "ku" => "Kurdish", "ky" => "Kyrgyz", "la" => "Latin",
      "lb" => "Luxembourgish", "lo" => "Lao", "lt" => "Lithuanian", "lv" => "Latvian",
      "mg" => "Malagasy", "mi" => "Maori", "mk" => "Macedonian", "ml" => "Malayalam",
      "mn" => "Mongolian", "mr" => "Marathi", "ms" => "Malay", "mt" => "Maltese",
      "my" => "Burmese", "ne" => "Nepali", "nl" => "Dutch", "no" => "Norwegian",
      "oc" => "Occitan", "or" => "Oriya", "pa" => "Punjabi", "pl" => "Polish",
      "ps" => "Pashto", "pt" => "Portuguese", "qu" => "Quechua", "rm" => "Romansh",
      "ro" => "Romanian", "ru" => "Russian", "rw" => "Kinyarwanda", "sa" => "Sanskrit",
      "sc" => "Sardinian", "sd" => "Sindhi", "se" => "Northern Sami", "si" => "Sinhala",
      "sk" => "Slovak", "sl" => "Slovenian", "sm" => "Samoan", "sn" => "Shona",
      "so" => "Somali", "sq" => "Albanian", "sr" => "Serbian", "ss" => "Swati",
      "st" => "Southern Sotho", "su" => "Sundanese", "sv" => "Swedish", "sw" => "Swahili",
      "ta" => "Tamil", "te" => "Telugu", "tg" => "Tajik", "th" => "Thai",
      "ti" => "Tigrinya", "tk" => "Turkmen", "tl" => "Tagalog", "tn" => "Tswana",
      "to" => "Tongan", "tr" => "Turkish", "ts" => "Tsonga", "tt" => "Tatar",
      "tw" => "Twi", "ug" => "Uyghur", "uk" => "Ukrainian", "ur" => "Urdu",
      "uz" => "Uzbek", "ve" => "Venda", "vi" => "Vietnamese", "vo" => "Volapük",
      "wa" => "Walloon", "wo" => "Wolof", "xh" => "Xhosa", "yi" => "Yiddish",
      "yo" => "Yoruba", "za" => "Zhuang", "zh" => "Chinese", "zu" => "Zulu",
      # Extended codes
      "grc" => "Ancient Greek", "ang" => "Old English", "fro" => "Old French",
      "gmh" => "Middle High German", "non" => "Old Norse", "peo" => "Old Persian",
      "sga" => "Old Irish", "syc" => "Classical Syriac"
    }.freeze

    def expand_lang(params)
      pos = params[:positional]
      return "" if pos.length < 2

      text = pos[1] || ""
      lit = params["lit"]

      if lit
        "#{text} (lit. '#{lit}')"
      else
        text
      end
    end

    def expand_lang_xx(template_name, params)
      pos = params[:positional]
      return "" if pos.empty?

      lang_code = template_name.sub("lang-", "")
      lang_name = LANGUAGE_NAMES[lang_code] || lang_code.upcase
      text = pos[0] || ""
      lit = params["lit"]

      if lit
        "#{lang_name}: #{text} (lit. '#{lit}')"
      else
        "#{lang_name}: #{text}"
      end
    end

    def expand_transl(params)
      pos = params[:positional]
      return "" if pos.empty?

      # {{transl|lang|text}} - just return the text
      pos[1] || pos[0] || ""
    end

    def expand_nihongo(params)
      pos = params[:positional]
      return "" if pos.empty?

      english = pos[0] || ""
      kanji = pos[1] || ""
      romaji = pos[2]

      parts = [english]
      parts << "(#{kanji}" if kanji && !kanji.empty?

      if romaji && !romaji.empty?
        parts[-1] += ", #{romaji})" if parts.length > 1
      elsif parts.length > 1
        parts[-1] += ")"
      end

      parts.join(" ")
    end

    # Blockquote template - extracts quoted text
    def expand_blockquote(params)
      pos = params[:positional]
      text = params["text"] || params["1"] || pos[0] || ""
      source = params["source"] || params["2"] || pos[1]

      result = text.strip
      result += " — #{source}" if source && !source.empty?
      result
    end

    # Fraction template - formats fractions
    def expand_fraction(params)
      pos = params[:positional]
      return "" if pos.empty?

      case pos.length
      when 1
        # Just denominator: {{frac|2}} -> 1/2
        "1/#{pos[0]}"
      when 2
        # Numerator and denominator: {{frac|1|2}} -> 1/2
        "#{pos[0]}/#{pos[1]}"
      when 3
        # Whole, numerator, denominator: {{frac|1|1|4}} -> 1+1/4
        "#{pos[0]}+#{pos[1]}/#{pos[2]}"
      else
        pos.join("/")
      end
    end

    # As of template - formats date reference
    def expand_as_of(params)
      pos = params[:positional]
      return "" if pos.empty?

      year = pos[0]
      month = pos[1]
      day = pos[2]

      if day && month && year
        "As of #{MONTH_NAMES[month.to_i - 1]} #{day}, #{year}"
      elsif month && year
        "As of #{MONTH_NAMES[month.to_i - 1]} #{year}"
      elsif year
        "As of #{year}"
      else
        ""
      end
    end
  end
end
