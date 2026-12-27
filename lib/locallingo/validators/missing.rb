# frozen_string_literal: true

require_relative "../drift"

module Locallingo
  module Validators
    # Reports keys present in the source locale but absent from a target locale.
    class Missing
      def initialize(cli_name: "lingo", drift: Drift.new)
        @cli_name = cli_name
        @drift = drift
      end

      # +source+ and +target+ are flat key=>value hashes for one target
      # +locale+; +locale_state+ is its loaded state.
      def call(source:, target:, locale:, locale_state: {})
        (source.keys - target.keys).map do |key|
          { type: :missing, locale:, key:, suggestion: suggestion_for(key, locale, locale_state[key]) }
        end
      end

      private

      # `translate` never fills a manual key, so its value has to be restored
      # or its overwrite asked for by name.
      def suggestion_for(key, locale, entry)
        return "Run: #{@cli_name} translate --locale #{locale}" unless @drift.manual?(entry)

        "The value of a manually-curated key was removed, and translate skips manual keys. Restore it, or run: " \
          "#{@cli_name} translate --locale #{locale} --force-key #{key} --include-manual"
      end
    end
  end
end
