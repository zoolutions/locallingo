# frozen_string_literal: true

require_relative "../state_reconciler"

module Locallingo
  module Validators
    # Reports state that no longer matches the locale files: entries of keys
    # that are gone, translated keys without a complete entry, and state files
    # of the source locale, which keeps none. It reports an entry exactly when
    # an unscoped `translate` would prune or record it.
    #
    # The messages never suggest `sync`: it would also mark outdated
    # translations current.
    class StateDrift
      def initialize(cli_name: "lingo", reconciler: StateReconciler.new)
        @cli_name = cli_name
        @reconciler = reconciler
      end

      # +source+ and +target+ are flat hashes; +locale_state+ is the target
      # locale's loaded state.
      def call(source:, target:, locale_state:, locale:)
        result = @reconciler.call(source:, target:, state: locale_state)
        dead = result.pruned.map do |key|
          violation(locale, key, dead_message(locale, manual: result.pruned_manual.include?(key)))
        end
        dead + result.recorded.map { |key| violation(locale, key, untracked_message(key, locale)) }
      end

      # +files+ are the basenames of the source locale's state files.
      def source_files(files:, locale:)
        files.map do |file|
          violation(locale, file, "The source locale keeps no state. Remove the file: #{@cli_name} normalize")
        end
      end

      private

      def violation(locale, key, suggestion) = { type: :state_drift, locale:, key:, suggestion: }

      def dead_message(locale, manual:)
        message = "State entry of a key gone from the locale files. Run: #{@cli_name} translate --locale #{locale}"
        return message unless manual

        "#{message} (the entry is manual: if the key was renamed, protect the new one with " \
          "#{@cli_name} accept-edits --locale #{locale} --key NEW_KEY)"
      end

      def untracked_message(key, locale)
        "Translated, but without a complete state entry. If the entry was deleted, restore it from version control; " \
          "if the value is hand-written, protect it: #{@cli_name} accept-edits --locale #{locale} --key #{key}. " \
          "Otherwise run: #{@cli_name} translate --locale #{locale}"
      end
    end
  end
end
