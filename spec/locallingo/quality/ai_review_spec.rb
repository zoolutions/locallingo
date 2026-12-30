# frozen_string_literal: true

require "spec_helper"

RSpec.describe Locallingo::Quality::AiReview do
  let(:calls) { [] }
  let(:permanent_error) { Class.new(StandardError) }
  let(:entry) { { "issue" => "stiff", "suggestion" => "Hi", "severity" => "warning" } }
  let(:malformed) { { "error" => "JSON::ParserError" } }

  def build_review
    permanent = permanent_error
    seen = calls
    provider = Object.new
    provider.define_singleton_method(:chat) do |payload:, **|
      seen << payload.keys
      yield(payload)
    end
    provider.define_singleton_method(:permanent_error?) { |error| error.is_a?(permanent) }
    review = described_class.new(provider:, model: "m", instructions: "x", locale: "en", log: ->(*, **) {})
    allow(review).to receive_messages(sleep: nil, warn: nil)
    review
  end

  def texts(*keys) = keys.to_h { |key| [key, "Text #{key}"] }

  it "retries a transient error with the backoff of a translation" do
    review = build_review { raise IOError, "timeout" }
    review.call(texts("a", "b"))

    expect(calls).to eq([%w[a b]] * 3)
    expect(review).to have_received(:sleep).with(2.0).ordered
    expect(review).to have_received(:sleep).with(4.0).ordered
    expect(review.unreviewed).to eq("a" => { "error" => "IOError" }, "b" => { "error" => "IOError" })
  end

  it "raises a permanent error on the first request, naming every key" do
    review = build_review { raise permanent_error, "refused" }

    expect { review.call(texts("a", "b")) }.to raise_error(permanent_error)
    expect(calls.size).to eq(1)
    expect(review.unreviewed.keys).to eq(%w[a b])
  end

  it "costs a malformed entry only its own key" do
    review = build_review do
      { "a" => entry, "b" => "fine", "c" => nil, "d" => {}, "e" => { "issue" => " ", "severity" => 3 } }
    end
    review.call(texts(*%w[a b c d e f]))

    expect(review.findings.map { |finding| finding[:key] }).to eq(["a"])
    expect(review.unreviewed).to eq(%w[b c d e].to_h { |key| [key, malformed] })
  end

  it "trusts no silence in a reply that names a key it was not sent" do
    review = build_review { { "a" => entry, "issues" => [] } }
    review.call(texts("a", "b"))

    expect(review.findings.size).to eq(1)
    expect(review.unreviewed).to eq("b" => malformed)
  end

  it "takes only the fields asked for, and any severity it does not know as info" do
    review = build_review do
      { "a" => entry.merge("key" => "z", "text" => "z", "source" => "z", "fix" => "z", "severity" => "Error"),
        "b" => entry.merge("severity" => "high"), "c" => entry.merge("severity" => 2) }
    end
    review.call(texts("a", "b", "c"))

    expect(review.findings.first).to eq(key: "a", text: "Text a", locale: "en", source: :ai, issue: "stiff",
                                        suggestion: "Hi", severity: :error)
    expect(review.findings.map { |finding| finding[:severity] }).to eq(%i[error info info])
  end

  it "halves an unparseable reply's texts, never resending them as they were" do
    review = build_review do |payload|
      raise JSON::ParserError, "unexpected token" if payload.key?("c")

      payload.key?("a") ? { "a" => entry } : {}
    end
    review.call(texts(*%w[a b c d]))

    expect(calls).to eq([%w[a b c d], %w[a b], %w[c d], %w[c], %w[d]])
    expect(review.findings.size).to eq(1)
    expect(review.unreviewed).to eq("c" => malformed)
  end

  it "stops halving after MAX_SPLITS" do
    review = build_review { raise JSON::ParserError, "All good!" }
    review.call(texts(*(1..100).map(&:to_s)))

    expect(calls.size).to eq(15)
    expect(review.unreviewed.size).to eq(100)
  end
end
