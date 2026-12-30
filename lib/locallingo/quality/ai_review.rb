# frozen_string_literal: true

require "json"

require_relative "../request_retry"

module Locallingo
  module Quality
    # One AI review of a `{ key => text }` hash. #findings holds the suggestion
    # hashes, #unreviewed the keys nobody reviewed: `{ key => { "error" => class } }`.
    #
    # - A transient error is retried (see RequestRetry); once the attempts are
    #   spent, every key sent has its class.
    # - A permanent error is raised; every key then has its class.
    # - A reply that cannot be parsed is not resent: the texts are halved, up to
    #   MAX_SPLITS times, so a bad reply costs only the keys around it.
    # - A malformed entry costs only its own key. An entry for a key that was
    #   not sent means the reply has another shape than the one asked for, so
    #   every key without a finding of its own is unreviewed.
    class AiReview
      include RequestRetry

      # At most 15 requests for a model that never answers in JSON.
      MAX_SPLITS = 3
      SEVERITIES = %i[error warning info].freeze
      MALFORMED = "JSON::ParserError"

      attr_reader :findings, :unreviewed

      # `log` is called as `log.call(message, level: :info)`.
      def initialize(provider:, model:, instructions:, locale:, log:)
        @provider = provider
        @model = model
        @instructions = instructions
        @locale = locale
        @log = log
        @findings = []
        @unreviewed = {}
      end

      def call(texts)
        reviewable, other = texts.partition { |_key, text| text.is_a?(String) }.map(&:to_h)
        skip(other.keys, "TypeError", "not a String: #{other.keys.join(", ")}") if other.any?
        review(reviewable) if reviewable.any?
      rescue StandardError => e
        texts.each_key { |key| @unreviewed[key] = { "error" => e.class.name } }
        raise
      end

      private

      def review(texts, splits = 0)
        reply = with_retries(@provider) do
          @provider.chat(model: @model, instructions: @instructions, payload: texts)
        end
      rescue JSON::ParserError => e
        return skip(texts.keys, e.class.name, e.message) if texts.size == 1 || splits == MAX_SPLITS

        log("Unparseable reply for #{texts.size} keys, splitting them: #{e.message}", level: :warn)
        texts.each_slice((texts.size / 2.0).ceil) { |half| review(half.to_h, splits + 1) }
      rescue StandardError => e
        raise if @provider.permanent_error?(e)

        skip(texts.keys, e.class.name, e.message)
      else
        collect(texts, reply)
      end

      def collect(texts, reply)
        found = reply.slice(*texts.keys).filter_map { |key, entry| finding(key, texts[key], entry) }
        @findings.concat(found)

        doubtful = (reply.keys - texts.keys).any? ? texts.keys : reply.keys
        malformed = doubtful - found.map { |suggestion| suggestion[:key] }
        skip(malformed, MALFORMED, "the reply is not in the shape asked for") if malformed.any?
      end

      # nil when +entry+ says nothing usable. Only the fields the prompt asks
      # for are taken: a reply cannot replace the key, the text or the source.
      def finding(key, text, entry)
        return unless entry.is_a?(Hash)

        entry = entry.transform_keys(&:to_sym)
        said = entry.slice(:issue, :suggestion).select { |_, value| value.is_a?(String) && !value.strip.empty? }
        return if said.empty?

        { key:, text:, locale: @locale, source: :ai, **said, severity: severity(entry[:severity]) }
      end

      def severity(value)
        SEVERITIES.find { |known| known.to_s == value.to_s.strip.downcase } || :info
      end

      def skip(keys, error, message)
        keys.each { |key| @unreviewed[key] = { "error" => error } }
        warn "⚠️  AI suggestion failed: #{message} (#{keys.size} #{keys.size == 1 ? "key" : "keys"} not reviewed)"
      end

      def log(message, level:) = @log.call(message, level:)
    end
  end
end
