# frozen_string_literal: true

module Locallingo
  module Validators
    # Reports state files that are not in canonical form (keys sorted, every
    # key in its own namespace's file, pretty-printed with a trailing newline),
    # so CI can require normalized state. Saves leave a non-canonical file
    # alone while its content is unchanged; `normalize` rewrites it.
    class StateFormat
      def initialize(cli_name: "lingo")
        @cli_name = cli_name
      end

      # +files+ are the basenames StateStore#normalize would rewrite for
      # +locale+ (its dry run).
      def call(files:, locale:)
        files.map do |file|
          {
            type: :state_format,
            locale:,
            key: file,
            suggestion: "State file is not in canonical form. Run: #{@cli_name} normalize"
          }
        end
      end
    end
  end
end
