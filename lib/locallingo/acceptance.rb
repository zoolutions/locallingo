# frozen_string_literal: true

require_relative "placeholders"
require_relative "glossary"

module Locallingo
  # The `accept` callable BatchTranslator runs on every translated value: the
  # placeholder tokens must match the source's and every glossary target for
  # the destination locale must be used. A rejected value is re-requested,
  # then reported with its reasons:
  # `{ "missing" => [...], "extra" => [...] }` (placeholders) and/or
  # `{ "glossary" => [terms] }`.
  module Acceptance
    module_function

    # nil when there is nothing to check, else
    # `->(key, source_text, translated) { true | reasons }`.
    def build(patterns:, glossary:, locale:)
      return nil if patterns.empty? && glossary.targets_for(locale).empty?

      ->(_key, source_text, translated) { verdict(source_text, translated, patterns:, glossary:, locale:) }
    end

    def verdict(source_text, translated, patterns:, glossary:, locale:)
      reasons = patterns.empty? ? {} : Placeholders.compare(source_text, translated, patterns).to_h
      missing = glossary.check(source: source_text, translation: translated, locale:, ignore: patterns)
      reasons = reasons.merge("glossary" => missing) if missing.any?
      reasons.empty? || reasons
    end
  end
end
