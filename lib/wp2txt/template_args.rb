# frozen_string_literal: true

module Wp2txt
  # The arguments of a template call, read the way MediaWiki reads them. An
  # argument is named when it holds an "=" outside nested markup; its name is
  # the text before that "=" (any characters, case kept), and both name and
  # value are trimmed. The other arguments are numbered from 1 in order and
  # kept as written. A later argument with the same name or number replaces
  # an earlier one, so in {{x|1=a|b}} the first argument is "b".
  class TemplateArgs
    # Highest number read as a position, so that a short call never makes a
    # long list. An argument numbered above it (only an explicit "100000=x"
    # can be) is read only by its number, args["100000"]
    MAX_POSITION = 1000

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
          values[number.to_s] = part
        end
      end
      new(values)
    end

    # Index of the first "=" not inside {{...}} or [[...]]
    def self.top_level_equals(part)
      depth = 0
      i = 0
      while i < part.length
        pair = part[i, 2]
        if pair == "{{" || pair == "[["
          depth += 1
          i += 2
        elsif pair == "}}" || pair == "]]"
          depth -= 1
          i += 2
        else
          return i if part[i] == "=" && depth <= 0

          i += 1
        end
      end
      nil
    end
    private_class_method :top_level_equals

    # What a template or function shows, with each "=" held as `literal`, so
    # that a template around it does not read the "=" as naming an argument.
    # Templates in it still to be expanded keep their own "=".
    def self.literal_equals(text, literal)
      return text unless literal && text.include?("=")

      depth = 0
      out = +""
      i = 0
      while i < text.length
        pair = text[i, 2]
        if pair == "{{" || (pair == "}}" && depth.positive?)
          depth += pair == "{{" ? 1 : -1
          out << pair
          i += 2
        else
          out << (text[i] == "=" && depth.zero? ? literal : text[i])
          i += 1
        end
      end
      out
    end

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
      (1..positional_count).map { |n| @values[n.to_s] }
    end

    # The highest position given
    def positional_count
      @positional_count ||= @values.keys.grep(/\A[1-9]\d{0,3}\z/).map(&:to_i).select { |n| n <= MAX_POSITION }.max || 0
    end

    # Arguments with names that are not numbers
    def named
      @values.reject { |key, _| key.match?(/\A[1-9]\d*\z/) }
    end

    # The shape the expander's handlers read: {positional: [...], "name" => value}.
    # A numbered argument skipped in the call reads as empty there.
    def to_params
      { positional: positional.map { |value| value.to_s.strip } }.merge(named)
    end
  end
end
