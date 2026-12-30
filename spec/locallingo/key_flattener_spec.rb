# frozen_string_literal: true

require "spec_helper"

RSpec.describe Locallingo::KeyFlattener do
  describe ".flatten" do
    it "flattens nested hashes to dotted keys" do
      nested = { "a" => { "b" => { "c" => "deep" } }, "x" => "top" }
      expect(described_class.flatten(nested)).to eq("a.b.c" => "deep", "x" => "top")
    end

    it "indexes string arrays with bracket notation" do
      nested = { "items" => %w[one two] }
      expect(described_class.flatten(nested)).to eq("items[0]" => "one", "items[1]" => "two")
    end

    it "flattens hashes inside arrays" do
      nested = { "rows" => [{ "name" => "a" }, { "name" => "b" }] }
      expect(described_class.flatten(nested)).to eq("rows[0].name" => "a", "rows[1].name" => "b")
    end
  end

  describe ".set_nested_value round-trip" do
    it "rebuilds a nested hash that flattens back to the same keys" do
      flat = { "a.b.c" => "deep", "items[0]" => "one", "items[1]" => "two", "rows[0].name" => "x" }
      nested = {}
      flat.each { |key, value| described_class.set_nested_value(nested, key, value) }

      expect(described_class.flatten(nested)).to eq(flat)
    end

    it "round-trips a single string-array index" do
      # The common real-world shape: a top-level key holding a list of strings.
      nested = {}
      described_class.set_nested_value(nested, "items[2]", "third")
      expect(described_class.flatten(nested)).to eq("items[2]" => "third")
    end
  end

  describe ".set_nested_value on a value of another shape" do
    def set(nested, key, value) = nested.tap { described_class.set_nested_value(nested, key, value) }

    {
      "text to block" => [{ "empty" => "Nothing" }, "empty.title", { "empty" => { "title" => "New" } }],
      "text to list" => [{ "steps" => "One" }, "steps[0]", { "steps" => ["New"] }],
      "text to list of blocks" => [{ "steps" => "One" }, "steps[0].name", { "steps" => [{ "name" => "New" }] }],
      "block to list" => [{ "steps" => { "a" => "One" } }, "steps[0]", { "steps" => ["New"] }],
      "block to list of blocks" => [{ "steps" => { "a" => "One" } }, "steps[0].name",
                                    { "steps" => [{ "name" => "New" }] }],
      "list to block" => [{ "steps" => ["One"] }, "steps.a", { "steps" => { "a" => "New" } }],
      "list item, text to block" => [{ "steps" => ["One"] }, "steps[0].name", { "steps" => [{ "name" => "New" }] }],
      "list item, block to text" => [{ "steps" => [{ "name" => "One" }] }, "steps[0]", { "steps" => ["New"] }],
      "block to text" => [{ "empty" => { "title" => "One" } }, "empty", { "empty" => "New" }],
      "number to block" => [{ "empty" => 5 }, "empty.title", { "empty" => { "title" => "New" } }],
      "boolean to block" => [{ "empty" => true }, "empty.title", { "empty" => { "title" => "New" } }]
    }.each do |change, (nested, key, expected)|
      it "gives it the shape of the key: #{change}" do
        expect(set(nested, key, "New")).to eq(expected)
      end
    end

    it "keeps the other keys and items of a container that fits" do
      nested = { "a" => { "b" => { "old" => "1" }, "c" => "2" }, "items" => [{ "name" => "x", "note" => "y" }, "z"] }

      set(nested, "a.b.new", "3")
      set(nested, "items[0].name", "4")
      set(nested, "items[3]", "5")

      expect(nested).to eq(
        "a" => { "b" => { "old" => "1", "new" => "3" }, "c" => "2" },
        "items" => [{ "name" => "4", "note" => "y" }, "z", nil, "5"]
      )
    end

    it "writes to a key YAML did not read as a string, instead of adding a second one" do
      expect(set({ 1 => "One", true => { "a" => "x" } }, "1.title", "New"))
        .to eq(1 => { "title" => "New" }, true => { "a" => "x" })
      expect(set({ true => { "a" => "x" } }, "true.a", "New")).to eq(true => { "a" => "New" })
      expect(set({ false => "x" }, "false", "New")).to eq(false => "New")
    end

    [{ "1" => "Text", 1 => "Integer" }, { 1 => "Integer", "1" => "Text" }].each do |nested|
      it "writes to the key .flatten reads when two read the same: #{nested.keys.map(&:class).join(", ")}" do
        set(nested, "1", "New")
        expect(described_class.flatten(nested)).to eq("1" => "New")
        expect(nested.values.count("New")).to eq(1)
      end
    end
  end
end
