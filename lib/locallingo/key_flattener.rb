# frozen_string_literal: true

module Locallingo
  # Converts between nested locale hashes (as loaded from YAML) and the flat
  # dotted-key representation the engine works in, and back.
  #
  # Flat keys use dot notation with bracket indices for arrays, e.g.
  # `items[0].name`. This is a faithful extraction of the algorithms that lived
  # in TranslationManager (flatten_hash / parse_key_segments / set_nested_value /
  # navigate_or_create) so the round-trip behavior is byte-identical.
  module KeyFlattener
    module_function

    # Flatten a nested hash to `{ "a.b.c" => "value" }`. Arrays are indexed with
    # bracket notation. Only leaf values are kept; the caller decides which types
    # to retain.
    def flatten(hash, prefix = "")
      result = {}
      hash.each do |key, value|
        full_key = prefix.empty? ? key.to_s : "#{prefix}.#{key}"
        case value
        when Hash
          result.merge!(flatten(value, full_key))
        when Array
          value.each_with_index do |item, i|
            if item.is_a?(String)
              result["#{full_key}[#{i}]"] = item
            elsif item.is_a?(Hash)
              result.merge!(flatten(item, "#{full_key}[#{i}]"))
            end
          end
        else
          result[full_key] = value
        end
      end
      result
    end

    # Set a flattened +key+ to +value+ inside the nested +hash+, creating
    # intermediate hashes/arrays as needed. The key decides the shape: a value
    # of another type where it needs a hash or an array is replaced.
    def set_nested_value(hash, key, value)
      segments = parse_key_segments(key)
      current = hash

      segments[0..-2].each do |segment|
        current = navigate_or_create(current, segment)
      end

      final_segment = segments.last
      if final_segment[:index]
        container(current, final_segment[:key], Array)[final_segment[:index]] = value
      else
        current[existing_key(current, final_segment[:key])] = value
      end
    end

    # Whether +hash+ has something where +key+ goes: its value, a value of
    # another shape, or (for a list item) the list.
    def holds?(hash, key)
      current = hash
      parse_key_segments(key).each do |segment|
        return true unless current.is_a?(Hash)

        at = existing_key(current, segment[:key])
        return false unless current.key?(at)
        return true if segment[:index]

        current = current[at]
      end
      true
    end

    # Parse a flattened key into segments, handling both dot notation and bracket
    # indices.
    #   "items[0].name" => [{key: "items", index: 0}, {key: "name", index: nil}]
    #   "matrix[0][1]"  => [{key: "matrix", index: 0}, {key: nil, index: 1}]
    def parse_key_segments(key)
      segments = []
      parts = key.split(".")

      parts.each do |part|
        if part =~ /^([^\[]*)\[(\d+)\](.*)$/
          base_key = ::Regexp.last_match(1)
          index = ::Regexp.last_match(2).to_i
          remainder = ::Regexp.last_match(3)

          segments << if base_key.empty?
                        { key: nil, index: }
                      else
                        { key: base_key, index: }
                      end

          while remainder =~ /^\[(\d+)\](.*)$/
            segments << { key: nil, index: ::Regexp.last_match(1).to_i }
            remainder = ::Regexp.last_match(2)
          end
        else
          segments << { key: part, index: nil }
        end
      end

      segments
    end

    # Navigate to or create the appropriate container (hash or array) for a
    # segment.
    def navigate_or_create(current, segment)
      if segment[:index]
        if segment[:key]
          container(container(current, segment[:key], Array), segment[:index], Hash)
        else
          ensure_array_size(current, segment[:index])
          current[segment[:index]] ||= {}
          current[segment[:index]]
        end
      else
        container(current, segment[:key], Hash)
      end
    end

    # The +type+ (Hash or Array) at +key+ of +parent+; a new one replaces
    # anything else that is there.
    def container(parent, key, type)
      key = existing_key(parent, key) if parent.is_a?(Hash)
      parent[key].is_a?(type) ? parent[key] : parent[key] = type.new
    end

    # The key of +hash+ that reads as +name+. YAML makes `1:` an Integer and
    # `yes:` a boolean, which .flatten names as strings. Of two that read the
    # same (`1:` and `"1":`) it is the last one, whose value .flatten returns.
    def existing_key(hash, name)
      hash.keys.select { |key| key.to_s == name }.fetch(-1, name)
    end

    def ensure_array_size(array, index)
      array << nil while array.size <= index
    end

    private_class_method :container, :existing_key
  end
end
