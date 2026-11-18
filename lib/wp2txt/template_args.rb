# frozen_string_literal: true

module Wp2txt
  # The arguments of a template call, read the way MediaWiki reads them. An
  # argument is named when it holds an "=" outside nested markup; its name is
  # the text before that "=" (any characters, case kept, trimmed). The other
  # arguments are numbered from 1 in order. A later argument with the same
  # name or number replaces an earlier one, so in {{x|1=a|b}} the first
  # argument is "b".
  class TemplateArgs
    # @param parts [Array<String>] the call's arguments, split at top-level pipes
    def self.parse(parts)
      values = {}
      number = 0
      parts.each do |part|
        eq = top_level_equals(part)
        if eq
          values[part[0...eq].strip] = part[(eq + 1)..].strip
        else
          number += 1
          values[number.to_s] = part.strip
        end
      end
      new(values)
    end

    # Index of the first "=" not inside {{...}} or [[...]]
    def self.top_level_equals(part)
      depth = 0
      part.each_char.with_index do |c, i|
        case c
        when "{", "[" then depth += 1
        when "}", "]" then depth -= 1
        when "="
          return i if depth <= 0
        end
      end
      nil
    end
    private_class_method :top_level_equals

    def initialize(values)
      @values = values
    end

    # @param key [String, Integer] a name, or the number of an argument
    def [](key)
      @values[key.to_s]
    end

    def key?(key)
      @values.key?(key.to_s)
    end

    # Numbered arguments from 1 up to the highest given (nil where one is missing)
    def positional
      highest = @values.keys.grep(/\A[1-9]\d*\z/).map(&:to_i).max || 0
      (1..highest).map { |n| @values[n.to_s] }
    end

    # Arguments with names that are not numbers
    def named
      @values.reject { |key, _| key.match?(/\A[1-9]\d*\z/) }
    end

    # The shape the expander's handlers read: {positional: [...], "name" => value}.
    # A numbered argument skipped in the call reads as empty there.
    def to_params
      { positional: positional.map { |value| value || "" } }.merge(named)
    end
  end
end
