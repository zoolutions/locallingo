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

    # What removed markup leaves in a translation: not a space, so the words
    # the translation separates stay apart. fold keeps it.
    GAP = "\u0001"

    # Line-breaking and block tags separate words; any other tag (`<b>`,
    # `<wbr>`, `<span>`) may sit inside one, so only its removal leaves a GAP.
    # Replaced elements (`<img>`, `<button>`) separate words too. `<p-x>` is a
    # custom element, not `<p>`.
    BREAK_TAGS = %w[
      br p div li ul ol dl dt dd h1 h2 h3 h4 h5 h6 tr td th thead tbody tfoot table caption hr blockquote pre
      section article header footer nav aside main form fieldset legend figure figcaption details summary
      address dialog menu option optgroup select img picture video audio iframe svg canvas object embed
      button label input textarea
    ].freeze
    BREAKS = %r{</?(?:#{BREAK_TAGS.join("|")})(?=[\s/>])[^<>]*>}i

    # A Kernel#format placeholder, with what follows its name (`%<x>.2f`).
    # `50%<br>` reads the same, so one after a number (and an optional space)
    # is a percent sign and a tag, and in a translation only the placeholders
    # its source holds are taken as one.
    FORMAT_PLACEHOLDER = /(?<![[:digit:]])(?<![[:digit:]][[:space:]])%<[^>]*>[-+0#]*[0-9]*(?:\.[0-9]+)?[[:alpha:]]?/
    INTERPOLATION = /%\{[^}]*\}/

    # Code, not text: a term inside one of these is not the term, so neither
    # side of a match reads them.
    MARKUP = [
      INTERPOLATION, # %{name}
      /<[^<>]*>/, # an HTML tag
      /\]\([^)]*\)/, # a Markdown link target
      # URLs and email addresses are bounded to ASCII (and Latin letters in a
      # URL's path), so they stop at text in a script written without spaces
      # (`请访问https://acme.com查看`).
      %r{[A-Za-z][A-Za-z0-9+.-]*://[\x21-\x7E\p{Latin}]+}, # a URL
      /[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/ # an email address
    ].freeze

    # Everything a term or target with `targets` must not hold.
    CODE = [FORMAT_PLACEHOLDER, *MARKUP].freeze

    # Raises Locallingo::Error on a malformed glossary; returns +entries+.
    def self.validate!(entries)
      return entries if entries.nil?
      raise Error, "glossary: expected a mapping of term => hint, got #{entries.inspect}" unless entries.is_a?(Hash)

      entries.each do |term, value|
        if blank?(term)
          raise Error, "glossary: a term must be a non-blank String (quote it in YAML), got #{term.inspect}"
        end

        next validate_entry!(term, value) if value.is_a?(Hash)
        next if value.is_a?(String)

        raise Error, "glossary: #{term.inspect} must map to a hint (a String) or a mapping with " \
                     "meaning and/or targets, got #{value.inspect}"
      end
      entries
    end

    def self.validate_entry!(term, entry)
      if entry.key?("targets") && CODE.any? { |pattern| term.match?(pattern) }
        raise Error, "glossary: #{term.inspect} has targets but holds a tag, placeholder, URL or email, " \
                     "which the check never reads; make it a hint (a String) or a plain-text term"
      end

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
        if blank?(target)
          raise Error, "glossary: #{term.inspect} target for #{locale} must be a non-blank String, " \
                       "got #{target.inspect}"
        end
        next unless CODE.any? { |pattern| target.match?(pattern) }

        raise Error, "glossary: #{term.inspect} target for #{locale} must be plain text " \
                     "(no tag, placeholder, URL or email), got #{target.inspect}"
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
    # +source+ uses the term; [] when every target is present. MARKUP, the
    # matches of +ignore+ (Regexps) and the source's format placeholders are
    # left out of both. A line-breaking or
    # block tag in the translation reads as a space (BREAKS); where other
    # markup was removed, the target may run across the gap, as a space or as
    # nothing: `ligne<br>de com<wbr>mande` holds `ligne de commande`. Words the
    # translation separates are never joined.
    def check(source:, translation:, locale:, ignore: [])
      ignore = Array(ignore)
      source_text = self.class.fold(without(source, [*ignore, FORMAT_PLACEHOLDER, *MARKUP], " "))
      translated = self.class.fold(without(translation_text(source, translation, ignore), MARKUP, GAP))

      targets_for(locale).filter_map do |term, target|
        term if uses?(source_text, term) && !translated.match?(across_gaps(target))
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

    # The translation with the matches of +ignore+ (read on the raw text, as
    # in the source), its source's format placeholders, its `%{name}`
    # interpolations and its line-breaking tags as spaces (a placeholder
    # stands for a value: a word of its own), before MARKUP leaves its GAPs.
    def translation_text(source, translation, ignore)
      text = without(translation, ignore, " ")
      placeholders = without(source, ignore, " ").scan(FORMAT_PLACEHOLDER).uniq
      text = placeholders.reduce(text) { |rest, token| rest.gsub(token, " ") }
      text.gsub(INTERPOLATION, " ").gsub(BREAKS, " ")
    end

    def without(text, patterns, gap) = patterns.reduce(text.to_s) { |rest, pattern| rest.gsub(pattern, gap) }

    # The folded target as a pattern that allows a GAP between any two of its
    # characters, and a GAP for any of its spaces.
    def across_gaps(target)
      parts = self.class.fold(target).chars.map { |char| char == " " ? "[ #{GAP}]+" : Regexp.escape(char) }
      Regexp.new(parts.join("#{GAP}*"))
    end

    def uses?(source_text, term)
      source_text.match?(/(?<![[:word:]])#{Regexp.escape(self.class.fold(term))}(?![[:word:]])/)
    end
  end
end
