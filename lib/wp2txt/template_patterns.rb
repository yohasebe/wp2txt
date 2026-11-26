# frozen_string_literal: true

require "json"
require_relative "template_args"

module Wp2txt
  # How each Wikipedia edition displays its most used inline templates, as
  # learned from the edition's own parser (scripts/fetch_template_patterns.rb):
  # a pattern of the displayed text with slots for the arguments, such as
  # "ドイツ語: {1}" for {{Lang-de|...}} on the Japanese edition.
  module TemplatePatterns
    DATA_PATH = File.join(__dir__, "data", "template_patterns.json")

    # Loaded once and made shareable, so that Ractors read the same data
    DATA = Ractor.make_shareable(File.exist?(DATA_PATH) ? JSON.parse(File.read(DATA_PATH)) : { "wikis" => {} })

    module_function

    def data
      @data || DATA
    end

    # Identifies the patterns in use, for the record of an extraction
    def digest
      data.dig("meta", "digest")
    end

    # The definition of a template on an edition, under its own name or another
    # name that redirects to it
    # @return [Hash, nil]
    def lookup(lang, name)
      wiki = data["wikis"][lang.to_s]
      return nil unless wiki

      key = normalize(name)
      wiki["templates"][key] || wiki["templates"][wiki["aliases"][key]]
    end

    # The displayed text of a call, or nil when the pattern does not tell how
    # the call shows: one learned from a number (n arguments, the first a
    # number) for a call with more arguments or other text first, and one
    # learned for a language code from n arguments for a call of another shape
    # (an argument missing, empty or named) or with a code not among those it
    # was learned from
    # @param definition [Hash] from lookup
    # @param args [TemplateArgs]
    # @return [String, nil]
    def render(definition, args)
      count = args.positional_count
      # No language code is a number: a year in its place is a date's
      return nil if (code_arg = definition["code_arg"]) && args[code_arg].to_s.strip.match?(/\A\p{Nd}+\z/)

      if (limit = definition["n"])
        if code_arg
          return nil if count != limit || !args.named.empty? || args.positional.any? { |v| v.to_s.strip.empty? }
          return nil if definition["codes"] && !definition["codes"].include?(args[code_arg].to_s.strip.downcase)
        elsif count > limit || !args[1].to_s.strip.match?(NUMBER)
          return nil
        end
      end

      # A template given one or two arguments may show other text than with three
      pattern = (count < 3 && definition["p#{count}"]) || definition["p"]
      if code_arg
        pattern = definition.dig("by_code", args[code_arg].to_s.strip.downcase) || pattern
      end
      # Each slot's value is put in as a token first, so that cleaning the
      # pattern's own brackets and spaces never touches what an argument holds
      values = []
      text = pattern.gsub(/\{([^{}]+)\}/) do
        value = slot_value(definition, args, ::Regexp.last_match(1))
        next "" if value.strip.empty?

        values << value
        "#{TOKEN_OPEN}#{values.size - 1}#{TOKEN_CLOSE}"
      end
      # Brackets left with nothing in them, where an argument was not given
      text = text.gsub(EMPTY_BRACKETS, "").gsub(/ {2,}/, " ").strip
      text.gsub(TOKEN) { values[::Regexp.last_match(1).to_i] }
    end

    # The value shown in a slot: a named argument given in its place, else the
    # argument itself, else, when that is empty, the one the template shows instead
    def slot_value(definition, args, slot, seen = [])
      return "" if seen.include?(slot)

      named = definition.fetch("replaces", {}).find { |param, target| target == slot && !args[param].to_s.empty? }
      return args[named[0]].to_s if named

      value = args[slot].to_s
      other = definition.fetch("fallback", {})[slot]
      value.strip.empty? && other ? slot_value(definition, args, other, seen + [slot]) : value
    end

    NUMBER = /\A[+\-−]?\d[\d.,\s  ']*\z/.freeze
    EMPTY_BRACKETS = /\s*(?:（\s*）|\(\s*\)|\[\s*\]|「\s*」|【\s*】)/
    TOKEN_OPEN = "\u{FDD2}"
    TOKEN_CLOSE = "\u{FDD3}"
    TOKEN = /#{TOKEN_OPEN}(\d+)#{TOKEN_CLOSE}/.freeze

    # A template name as MediaWiki matches it: spaces for underscores, single
    # spaces, and a capital first letter
    def normalize(name)
      text = name.to_s.tr("_", " ").gsub(/\s+/, " ").strip
      text.empty? ? text : text[0].upcase + text[1..]
    end
  end
end
