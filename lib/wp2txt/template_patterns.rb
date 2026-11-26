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
    # (an argument missing or empty) or with a code not among those it was
    # learned from. A call with a named argument the template is known to show
    # or to be shown otherwise with is shown by the pattern learned with that
    # argument, where the call gives no other and the pattern fits it, or else
    # by its pattern followed by the values of those the template shows, each once
    # @param definition [Hash] from lookup
    # @param args [TemplateArgs]
    # @return [String, nil]
    def render(definition, args)
      count = args.positional_count
      # No language code is a number: a year in its place is a date's
      return nil if (code_arg = definition["code_arg"]) && args[code_arg].to_s.strip.match?(/\A\p{Nd}+\z/)

      if (limit = definition["n"])
        if code_arg
          return nil if count != limit || args.positional.any? { |v| v.to_s.strip.empty? }
          return nil if definition["codes"] && !definition["codes"].include?(args[code_arg].to_s.strip.downcase)
          # Learned with no named argument: one not known to change nothing is not told
          return nil unless (given_named(definition, args) - known_named(definition)).empty?
        elsif count > limit || !args[1].to_s.strip.match?(NUMBER)
          return nil
        end
      end

      # A template given one or two arguments may show other text than with three
      pattern = (count < 3 && definition["p#{count}"]) || definition["p"]
      if code_arg
        pattern = definition.dig("by_code", args[code_arg].to_s.strip.downcase) || pattern
      end
      return fill(definition, args, pattern) if pattern.empty?

      replaces = definition.fetch("replaces", {})
      # Those not known to change the text are not told, as with no named argument
      given = given_named(definition, args) & (known_named(definition) + replaces.keys)
      # Those standing in for an argument are shown by the pattern, one for each
      changing = (given - standing_in(definition, args)) & known_named(definition)
      return fill(definition, args, pattern) if changing.empty?

      # Learned with the arguments the pattern shows, those not given left empty
      with = definition.dig("with", given[0]) if given.size == 1
      return fill(definition, args, with) if with && with_fits?(definition, args, pattern, with, given[0])

      # Otherwise the pattern, followed by the values of those it shows that
      # hold a word or a number (a separator such as "、" holds neither)
      text = fill(definition, args, pattern)
      shown = definition.fetch("shows", [])
      values = args.named.select { |name, _| changing.include?(name) && shown.include?(name) }.values
      values.map { |value| value.to_s.strip }.select { |value| value.match?(/[\p{L}\p{N}]/) }.each do |value|
        text = "#{text} #{value}".strip unless link_text(text).include?(link_text(value))
      end
      text
    end

    # Text with each link as the text it shows, to tell a value already shown
    def link_text(text)
      text.gsub(/\[\[(?:[^\[\]|]*\|)?([^\[\]|]*)\]\]/, '\1')
    end

    # Whether the pattern learned with a named argument shows the call: it
    # keeps the arguments of the call's pattern unless it shows the named one
    # in their place (for a call of fewer arguments, it keeps them whatever it
    # shows), and an argument the call leaves empty is not joined to its text
    def with_fits?(definition, args, pattern, with, name)
      slots = with.scan(/\{(\d+)\}/).flatten
      keeps = (pattern.scan(/\{(\d+)\}/).flatten - slots).empty?
      return false unless keeps || (pattern == definition["p"] && with.include?("{#{name}}"))

      slots.none? do |slot|
        next false unless slot_value(definition, args, slot).strip.empty?

        with.scan(/(.)?\{#{slot}\}(.)?/).flatten.compact.any? { |c| !c.match?(/[\s{}()\[\]（）「」【】]/) }
      end
    end

    # The named arguments a call gives in place of its arguments: for each
    # argument, the first of those standing in for it that has a value
    def standing_in(definition, args)
      definition.fetch("replaces", {}).reject { |param, _| args[param].to_s.empty? }
                .group_by { |_, slot| slot }.map { |_, params| params[0][0] }
    end

    # Named arguments of a call, given a value, other than those that change
    # nothing and those given a value the template reads as off
    def given_named(definition, args)
      ignores = definition.fetch("ignores", [])
      off = definition.fetch("off", {})
      args.named.reject do |name, value|
        value = value.to_s.strip
        value.empty? || ignores.include?(name) || off.fetch(name, []).include?(value)
      end.keys
    end

    # Named arguments known to be shown or to change the text
    def known_named(definition)
      definition.fetch("shows", []) + definition.fetch("with", {}).keys
    end

    def fill(definition, args, pattern)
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
