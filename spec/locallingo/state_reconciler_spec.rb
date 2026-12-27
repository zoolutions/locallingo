# frozen_string_literal: true

require "spec_helper"

RSpec.describe Locallingo::StateReconciler do
  subject(:reconciler) { described_class.new }

  def hash(text) = Locallingo::StateStore.hash(text)

  let(:source) { { "a.x" => "X", "a.y" => "Y" } }
  let(:target) { { "a.x" => "X-de", "a.y" => "Y-de" } }
  let(:entry) { { "source_hash" => hash("X"), "target_hash" => hash("X-de") } }

  it "prunes the entries of keys gone from the target, naming the manual ones" do
    state = { "a.x" => entry, "a.y" => entry, "a.old" => entry, "a.older" => entry.merge("manual" => true) }

    result = reconciler.call(source:, target:, state:)

    expect(result.pruned).to eq(%w[a.old a.older])
    expect(result.pruned_manual).to eq(%w[a.older])
    expect(result.state.keys).to eq(%w[a.x a.y])
    expect(state.size).to eq(4)
  end

  it "keeps a manual entry whose value was removed while the source has the key" do
    state = { "a.x" => entry.merge("manual" => true), "a.y" => entry }

    result = reconciler.call(source:, target: {}, state:)

    expect(result.pruned).to eq(%w[a.y])
    expect(result.state).to eq("a.x" => entry.merge("manual" => true))
  end

  it "keeps an entry whose key only the target still has, and records none for one without" do
    result = reconciler.call(source: {}, target:, state: { "a.x" => entry })

    expect(result).not_to be_changed
    expect(result.state).to eq("a.x" => entry)
  end

  it "records a baseline for an untracked translation, a blank one included" do
    result = reconciler.call(source:, target: { "a.x" => "X-de", "a.y" => "" }, state: {})

    expect(result.recorded).to eq(%w[a.x a.y])
    expect(result.state).to eq("a.x" => entry, "a.y" => { "source_hash" => hash("Y"), "target_hash" => hash("") })
  end

  it "adds only the missing hash of a half entry" do
    state = { "a.x" => { "source_hash" => "stale000", "manual" => true }, "a.y" => { "target_hash" => "cafecafe" } }

    result = reconciler.call(source:, target:, state:)

    expect(result.recorded).to eq(%w[a.x a.y])
    expect(result.state).to eq(
      "a.x" => { "source_hash" => "stale000", "target_hash" => hash("X-de"), "manual" => true },
      "a.y" => { "source_hash" => hash("Y"), "target_hash" => "cafecafe" }
    )
  end

  it "replaces an entry that is not an object" do
    result = reconciler.call(source:, target: { "a.x" => "X-de" }, state: { "a.x" => nil })

    expect(result.state).to eq("a.x" => entry)
  end

  it "leaves outdated and hand-edited entries as they are" do
    state = { "a.x" => { "source_hash" => "stale000", "target_hash" => hash("X-de") },
              "a.y" => { "source_hash" => hash("Y"), "target_hash" => "cafecafe" } }

    result = reconciler.call(source:, target:, state:)

    expect(result).not_to be_changed
    expect(result.state).to eq(state)
  end

  it "changes nothing the second time" do
    first = reconciler.call(source:, target:, state: { "a.old" => entry, "a.x" => { "source_hash" => "1" } })

    expect(reconciler.call(source:, target:, state: first.state)).not_to be_changed
  end
end
