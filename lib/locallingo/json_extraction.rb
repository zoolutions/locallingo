# frozen_string_literal: true

require "json"

module Locallingo
  # Extracts a JSON object from an LLM response.
  #
  # Not every provider has a native "JSON-only" mode (Anthropic, unlike OpenAI's
  # `response_format: json_object`, does not), so a model may wrap its object in
  # a ```json fence or add a sentence of prose around it. This recovers the
  # object from those shapes.
  #
  # The naive `text[/\{.*\}/m]` (greedy) is unsafe: a brace anywhere in the
  # surrounding prose — very likely here, since the translation prompts are all
  # about preserving `%{placeholder}`s the model may echo — extends the captured
  # span past the real object and JSON.parse raises. So we try, in order: the
  # whole string, then a brace-balanced scan (inside a fence or not) that respects
  # string literals and escapes, and merges the objects it finds. Objects that
  # give one key different values are an error.
  #
  # An object that is cut off or invalid is never searched for a smaller one
  # inside it: that would pass a fragment of a truncated reply off as all of it.
  module JsonExtraction
    module_function

    # Returns the parsed Hash, or raises JSON::ParserError if no JSON object can
    # be recovered (or the top-level value is not an object).
    def extract_object(content)
      text = content.to_s.strip

      fenced = fenced_block(text)
      parsed = try_parse(text) ||
               (try_parse(fenced) if fenced&.start_with?("[")) ||
               scanned_objects(text) ||
               raise_parse_error(text, fenced)

      # Both callers treat the result as a key->value Hash, so reject a
      # top-level array (or any non-object) here with a clear contract error
      # rather than letting `.keys`/`.map` fail confusingly downstream.
      return parsed if parsed.is_a?(Hash)

      raise JSON::ParserError, "Expected a top-level JSON object, got #{parsed.class}"
    end

    # nil on failure so the `||` chain falls through to the next strategy.
    def try_parse(candidate)
      return nil if candidate.nil?

      JSON.parse(candidate)
    rescue JSON::ParserError
      nil
    end

    # Raise the most useful parse error. A complete fence that fails to parse
    # holds the real fault (e.g. an unescaped quote inside a value); parsing the
    # raw text would only report the fence itself at line 1.
    def raise_parse_error(text, fenced)
      begin
        JSON.parse(fenced || text)
      rescue JSON::ParserError => e
        raise e unless fenced

        raise JSON::ParserError, "#{e.message} (inside the fenced block)"
      end
      raise JSON::ParserError, "No single JSON object in the reply"
    end

    def fenced_block(text)
      blocks = text.scan(/```(?:json)?\s*(\{.*?\}|\[.*?\])\s*```/m)
      blocks.first&.first if blocks.size == 1
    end

    # The top-level objects in the text, merged, or nil when there is none.
    # A brace that opens no JSON object (e.g. a `%{name}` placeholder echoed in
    # prose) is passed over; one that does (`{"`) but cannot be read makes the
    # whole reply unreadable.
    def scanned_objects(text)
      found = nil
      offset = text.index("{")

      while offset
        candidate = balanced_object(text, offset)
        parsed = try_parse(candidate)
        return nil if parsed ? misplaced?(parsed, found, text[0...offset]) : text.match?(/\G\{\s*"/, offset)

        found = (found || {}).merge(parsed) if parsed
        offset = text.index("{", offset + (candidate ? candidate.length : 1))
      end

      found
    end

    # True for an entry of an array, and for a second answer to a key already
    # +found+ (e.g. the input echoed): neither answer can be trusted.
    def misplaced?(object, found, before)
      before.rstrip.end_with?("[") || !!found&.any? { |key, value| object.key?(key) && object[key] != value }
    end

    # Scan from `start` tracking brace depth, ignoring braces inside string
    # literals (honoring backslash escapes), and return the substring up to the
    # matching close brace (or nil if unbalanced).
    def balanced_object(text, start)
      depth = 0
      in_string = false
      escaped = false

      text[start..].each_char.with_index do |char, index|
        if in_string
          if escaped then escaped = false
          elsif char == "\\" then escaped = true
          elsif char == '"' then in_string = false
          end
          next
        end

        case char
        when '"' then in_string = true
        when "{" then depth += 1
        when "}"
          depth -= 1
          return text[start, index + 1] if depth.zero?
        end
      end

      nil
    end
  end
end
