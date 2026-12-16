# frozen_string_literal: true

module Locallingo
  # The configured `glossary`: domain terms the model must not paraphrase.
  #
  # An entry is either a String (a hint for the prompt, as it always was) or a
  # Hash with an optional `meaning` and `targets`, the exact term to use per
  # locale:
  #
  #   glossary:
  #     "Acme": "the product name; never translate"
  #     "order line":
  #       meaning: "one item on an order"
  #       targets: { fr: "ligne de commande", de: "Bestellposition" }
  #
  # A target is enforced by #check: when a source text contains the term (whole
  # words, case-insensitive), its translation must contain the target
  # (case-insensitive substring, so inflected and compound forms still match).
  # Pure over its entries; nothing is cached.
  class Glossary
    ENTRY_KEYS = %w[meaning targets].freeze

    # Interpolation placeholders (`%{name}`, `%<name>s`) and HTML tags: a term
    # inside them is code, not text, so neither side of a match reads them.
    MARKUP = [/%\{[^}]*\}/, /%<[^>]*>[[:alpha:]]?/, /<[^<>]*>/].freeze

    # Raises Locallingo::Error on a malformed glossary; returns +entries+.
    def self.validate!(entries)
      return entries if entries.nil?
      raise Error, "glossary: expected a mapping of term => hint, got #{entries.inspect}" unless entries.is_a?(Hash)

      entries.each do |term, value|
        if blank?(term)
          raise Error, "glossary: a term must be a non-blank String (quote it in YAML), got #{term.inspect}"
        end

        validate_entry!(term, value) if value.is_a?(Hash)
      end
      entries
    end

    def self.validate_entry!(term, entry)
      unknown = entry.keys - ENTRY_KEYS
      if unknown.any?
        raise Error, "glossary: #{term.inspect} has unknown key(s) #{unknown.map(&:inspect).join(", ")} " \
                     "(allowed: \"meaning\", \"targets\")"
      end

      meaning = entry["meaning"]
      raise Error, "glossary: #{term.inspect} meaning must be a String" unless meaning.nil? || meaning.is_a?(String)

      validate_targets!(term, entry.fetch("targets", {}))
    end

    def self.validate_targets!(term, targets)
      raise Error, "glossary: #{term.inspect} targets must map locale => term" unless targets.is_a?(Hash)

      targets.each do |locale, target|
        if blank?(locale)
          raise Error, "glossary: #{term.inspect} target locale #{locale.inspect} must be a String (quote it in YAML)"
        end
        next unless blank?(target)

        raise Error, "glossary: #{term.inspect} target for #{locale} must be a non-blank String, got #{target.inspect}"
      end
    end

    def self.blank?(value) = !value.is_a?(String) || value.strip.empty?

    # Case-folded and single-spaced (any Unicode space): what both sides of a
    # match compare. No Unicode normalization: String#unicode_normalize reads
    # tables a non-main Ractor cannot reach, so write targets composed (NFC).
    def self.fold(text) = text.to_s.downcase(:fold).gsub(/[[:space:]]+/, " ").strip

    private_class_method :validate_entry!, :validate_targets!, :blank?

    def initialize(entries)
      @entries = self.class.validate!(entries || {})
      freeze
    end

    # `{ term => target }` for the terms with a target for +locale+.
    def targets_for(locale)
      @entries.each_with_object({}) do |(term, value), targets|
        target = value.is_a?(Hash) ? value.fetch("targets", {})[locale.to_s] : nil
        targets[term] = target if target
      end
    end

    # The terms whose target for +locale+ is missing from +translation+ although
    # +source+ uses the term; [] when every target is present. Placeholders,
    # HTML tags and the matches of +ignore+ (Regexps) are left out of both.
    def check(source:, translation:, locale:, ignore: [])
      patterns = MARKUP + Array(ignore)
      source_text = self.class.fold(without(source, patterns))
      translated = self.class.fold(without(translation, patterns))

      targets_for(locale).filter_map do |term, target|
        term if uses?(source_text, term) && !translated.include?(self.class.fold(target))
      end
    end

    # One prompt line per entry, the target shown for +locale+ only.
    def prompt_lines(locale)
      @entries.map do |term, value|
        next "- \"#{term}\" = #{value}" unless value.is_a?(Hash)

        line = "- \"#{term}\""
        line << " = #{value["meaning"]}" if value["meaning"]
        target = value.fetch("targets", {})[locale.to_s]
        line << " (use exactly: \"#{target}\")" if target
        line
      end
    end

    private

    def without(text, patterns) = patterns.reduce(text.to_s) { |rest, pattern| rest.gsub(pattern, " ") }

    def uses?(source_text, term)
      source_text.match?(/(?<![[:word:]])#{Regexp.escape(self.class.fold(term))}(?![[:word:]])/)
    end
  end
end
