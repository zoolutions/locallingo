# frozen_string_literal: true

require "json"

module Locallingo
  # The retry both AI passes share: a transient provider error is retried with
  # backoff and re-raised once the attempts are spent. A permanent one (the
  # provider's `permanent_error?`) is raised at once, and so is a reply that
  # cannot be parsed: sent again as-is, it would fail again.
  #
  # The including class answers `log(message, level:)`.
  module RequestRetry
    MAX_RETRIES = 3
    BASE_SLEEP_DURATION = 1.0

    private

    def with_retries(provider)
      attempts = 0
      begin
        yield
      rescue JSON::ParserError
        raise
      rescue StandardError => e
        raise if provider.permanent_error?(e)

        attempts += 1
        raise if attempts >= self.class::MAX_RETRIES

        delay = self.class::BASE_SLEEP_DURATION * (2**attempts)
        log("  Request failed (attempt #{attempts}), retrying in #{delay}s: #{e.message}", level: :warn)
        sleep(delay)
        retry
      end
    end
  end
end
