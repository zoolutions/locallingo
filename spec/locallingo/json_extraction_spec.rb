# frozen_string_literal: true

require "spec_helper"

RSpec.describe Locallingo::JsonExtraction do
  describe ".extract_object" do
    it "parses a bare JSON object" do
      expect(described_class.extract_object('{"a":"1","b":"2"}')).to eq("a" => "1", "b" => "2")
    end

    it "recovers an object from a ```json fenced block" do
      content = "Here you go:\n```json\n{\"key\": \"value\"}\n```\nDone."
      expect(described_class.extract_object(content)).to eq("key" => "value")
    end

    it "recovers an object wrapped in prose" do
      content = 'Sure! {"greeting.hi": "Hallo"} is the translation.'
      expect(described_class.extract_object(content)).to eq("greeting.hi" => "Hallo")
    end

    it "ignores a stray %{placeholder} brace before the real object" do
      content = 'Preserved %{name} then: {"msg": "Hei %{name}"}'
      expect(described_class.extract_object(content)).to eq("msg" => "Hei %{name}")
    end

    it "raises on a truncated object instead of returning an entry inside it" do
      expect { described_class.extract_object('{"a": {"issue": "x"}, "b": {"iss') }.to raise_error(JSON::ParserError)
    end

    it "raises on an invalid object instead of returning an empty one inside it" do
      expect { described_class.extract_object('Here: {"a": "Use "{}" here"}') }.to raise_error(JSON::ParserError)
    end

    it "merges the objects of a reply that holds several, fenced or not" do
      bare = %({"a": "1"}\n{"b": "2"})
      fenced = %(```json\n{"a": "1"}\n```\nand\n```json\n{"b": "2"}\n```)
      expect([bare, fenced].map { |text| described_class.extract_object(text) }).to all(eq("a" => "1", "b" => "2"))
    end

    it "raises when two objects give one key different values" do
      echoed = 'Here: {"a": "Hallo"}. The original was {"a": "Hello"}'
      fenced = %(```json\n{"a": "1"}\n```\nor {"a": "2"})
      expect { described_class.extract_object(echoed) }.to raise_error(JSON::ParserError)
      expect { described_class.extract_object(fenced) }.to raise_error(JSON::ParserError)
    end

    it "passes over an empty object and a lone brace before the real one" do
      expect(described_class.extract_object('Keep {} and { as is: {"a": "1"}')).to eq("a" => "1")
      expect(described_class.extract_object("Nothing to improve: {}")).to eq({})
    end

    it "raises for a top-level array" do
      expect { described_class.extract_object('["a","b"]') }
        .to raise_error(JSON::ParserError, /top-level JSON object/)
      expect { described_class.extract_object(%(Here:\n```json\n[{"a": "1"}]\n```)) }
        .to raise_error(JSON::ParserError, /top-level JSON object/)
      expect { described_class.extract_object('Here: [ {"a": "1"}, {"b": "2"} ]') }.to raise_error(JSON::ParserError)
    end

    it "names the parse error inside a complete fence, not the fence itself" do
      content = <<~TEXT
        ```json
        {
          "app.greeting": "Hallo",
          "app.quoted": ""%{name}" ist der Liste beigetreten"
        }
        ```
      TEXT

      expect { described_class.extract_object(content) }.to raise_error(JSON::ParserError) { |error|
        expect(error.message).to include("%{name}")
        expect(error.message).to include("inside the fenced block")
        expect(error.message).not_to include("```")
      }
    end

    it "raises when no JSON object can be recovered" do
      expect { described_class.extract_object("no json here at all") }
        .to raise_error(JSON::ParserError)
    end
  end
end
