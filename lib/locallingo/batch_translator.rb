# frozen_string_literal: true

require "json"

require_relative "request_retry"

module Locallingo
  # Sends keys to the provider in batches and collects the translations.
  #
  # - Transport/API errors retry the same payload with backoff. A permanent one
  #   (the provider's `permanent_error?`) is raised on the first request;
  #   `translations`, `failed` and `rejections` then hold what came before it.
  # - A reply that cannot be parsed is never resent as-is: one bad value (e.g.
  #   an unescaped quote) would fail it again. The batch is halved instead,
  #   down to single keys, so a bad value costs only its own key.
  # - Keys the model omitted are re-batched for a few rounds; keys whose own
  #   one-key reply could not be parsed are not.
  # - A value the `accept` callable rejects is treated like an omitted key: it
  #   joins those rounds, and is reported with its reason if still rejected.
  #   So is a value that is not text (`{ "error" => "JSON::ParserError" }`), and,
  #   without a reason, a blank one.
  # - A blank source text is its own translation and is never sent.
  class BatchTranslator
    include RequestRetry

    MAX_MISSING_RETRIES = 2

    # The translations accepted so far by the last #call, and the reasons of
    # the keys it could not translate (see #call).
    attr_reader :translations, :rejections

    # `log` is called as `log.call(message, level: :info)`.
    #
    # A batch closes at `batch_size` keys or `max_batch_chars` characters of
    # source text, whichever comes first; a single oversized value goes alone.
    # `pause` is the sleep after each batch (0 in a background job).
    # `accept` is called as `accept.call(key, source_text, translated_text)`
    # and returns true to keep the value, or a Hash: the rejection reason.
    def initialize(provider:, model:, batch_size:, log:, max_batch_chars: nil, pause: BASE_SLEEP_DURATION,
                   accept: nil)
      @provider = provider
      @model = model
      @batch_size = batch_size
      @max_batch_chars = max_batch_chars
      @pause = pause
      @log = log
      @accept = accept
      reset
    end

    # The keys the last #call has requested so far without a translation.
    def failed = @requested.uniq - @translations.keys

    # Translates `keys` (looked up in `source`) and returns
    # `[translations, failed_keys, rejections]`; `rejections` maps each failed
    # key whose reply in its last round `accept` rejected to the reason, and
    # each whose request failed in it to `{ "error" => "<error class>" }`.
    def call(source, keys, instructions:)
      @source = source
      @instructions = instructions
      reset

      blank, due = keys.partition { |key| source.key?(key) && source[key].to_s.strip.empty? }
      blank.each { |key| @translations[key] = source[key].to_s }
      retry_missing(translate_keys(due)) if due.any?
      report_failed
      [@translations, failed, @rejections]
    end

    private

    def reset
      @requested = []
      @unparseable = []
      @rejections = {}
      @translations = {}
    end

    def retry_missing(missing)
      missing -= @unparseable
      round = 0
      while missing.any? && round < MAX_MISSING_RETRIES
        round += 1
        log("  Retry round #{round}: #{missing.size} keys remaining...")
        sleep(BASE_SLEEP_DURATION * (2**round))
        missing = translate_keys(missing) - @unparseable
      end
    end

    def report_failed
      return if failed.empty?

      log("  WARNING: #{failed.size} keys failed after all retries:", level: :warn)
      failed.each { |key| log("    - #{key}", level: :warn) }
    end

    # Returns the keys that got no accepted translation.
    def translate_keys(keys)
      batches(keys).each do |batch|
        translate_batch(batch.to_h { |key| [key, @source[key]] })
        sleep(@pause) if @pause.positive?
      end

      keys.reject { |key| @translations.key?(key) }
    end

    # Per reply, so what one request translated outlives an error in the next.
    def collect(keys, reply)
      @requested.concat(keys)
      keys.each do |key|
        @translations[key] = reply[key] if text?(key, reply[key]) && accepted?(key, reply[key])
      end
    end

    # A nested object or a number would be written as the translation, and a
    # blank one would read as translated.
    def text?(key, value)
      return false if value.nil?

      unless value.is_a?(String)
        @rejections[key] = { "error" => JSON::ParserError.name }
        log("  Rejected #{key}: expected text, got #{value.class}", level: :warn)
        return false
      end

      !value.strip.empty?
    end

    def accepted?(key, value)
      return true unless @accept

      verdict = @accept.call(key, @source[key], value)
      return true if verdict == true

      @rejections[key] = verdict.is_a?(Hash) ? verdict : {}
      log("  Rejected #{key}: #{@rejections[key]}", level: :warn)
      false
    end

    def batches(keys)
      return keys.each_slice(@batch_size).to_a unless @max_batch_chars

      keys.each_with_object([[]]) do |key, groups|
        groups << [] if full?(groups.last, key)
        groups.last << key
      end
    end

    def full?(batch, key)
      return false if batch.empty?

      batch.size >= @batch_size || chars(batch) + chars([key]) > @max_batch_chars
    end

    def chars(batch) = batch.sum { |key| @source[key].to_s.length }

    def translate_batch(payload)
      return if payload.empty?

      reply = request_batch(payload)
    rescue JSON::ParserError => e
      split_unparseable_batch(payload, e)
    else
      collect(payload.keys, reply)
    end

    def split_unparseable_batch(payload, error)
      if payload.size == 1
        log("  Unparseable reply for #{payload.keys.first}: #{error.message}", level: :error)
        @requested.concat(payload.keys)
        @unparseable.concat(payload.keys)
        clear_reasons(payload)
        return
      end

      log("  Unparseable reply for #{payload.size} keys, splitting the batch: #{error.message}", level: :warn)
      payload.each_slice((payload.size / 2.0).ceil) { |half| translate_batch(half.to_h) }
    end

    # A new reply replaces the reason of the round before. Not earlier: a
    # permanent error leaves the key failed for that reason.
    def clear_reasons(payload) = payload.each_key { |key| @rejections.delete(key) }

    def request_batch(payload)
      result = with_retries(@provider) do
        @provider.chat(model: @model, instructions: @instructions, payload:)
      end
      clear_reasons(payload)
      log("  Batch translated: #{result.keys.size}/#{payload.keys.size} keys")
      result
    rescue JSON::ParserError
      raise
    rescue StandardError => e
      raise if @provider.permanent_error?(e)

      log("  Translation batch failed after #{MAX_RETRIES} retries: #{e.message}", level: :error)
      payload.each_key { |key| @rejections[key] = { "error" => e.class.name } }
      {}
    end

    def log(message, level: :info) = @log.call(message, level:)
  end
end
