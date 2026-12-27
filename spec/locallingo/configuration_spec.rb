# frozen_string_literal: true

require "spec_helper"

RSpec.describe Locallingo::Configuration do
  it "falls back to shipped defaults when no config file exists" do
    Dir.mktmpdir do |root|
      config = described_class.load(root_path: root)
      expect(config.source_locale).to eq("en")
      expect(config.target_locales).to eq(%w[de sv])
      expect(config.provider).to eq(:openai)
    end
  end

  it "merges user defaults over shipped defaults" do
    with_app(locales: {}, config: { "target_locales" => %w[fr af], "provider" => "anthropic" }) do |root|
      config = config_for(root)
      expect(config.target_locales).to eq(%w[fr af])
      expect(config.provider).to eq(:anthropic)
      # untouched keys keep shipped defaults
      expect(config.batch_size).to eq(20)
    end
  end

  describe "translate batching" do
    it "has no character budget and a 1 second pause by default" do
      Dir.mktmpdir do |root|
        config = described_class.load(root_path: root)
        expect(config.max_batch_chars).to be_nil
        expect(config.pause).to eq(1.0)
      end
    end

    it "reads translate.max_batch_chars and translate.pause" do
      with_app(locales: {}, config: { "translate" => { "max_batch_chars" => 4000, "pause" => 0 } }) do |root|
        config = config_for(root)
        expect(config.max_batch_chars).to eq(4000)
        expect(config.pause).to eq(0)
        expect(config.batch_size).to eq(20)
      end
    end

    it "falls back to the 1 second pause when the shipped default is absent" do
      config = described_class.new(root_path: Dir.pwd, data: { "translate" => {} })
      expect(config.pause).to eq(Locallingo::BatchTranslator::BASE_SLEEP_DURATION)
    end
  end

  describe "#placeholders" do
    it "is an empty list by default" do
      Dir.mktmpdir { |root| expect(described_class.load(root_path: root).placeholders).to eq([]) }
    end

    it "compiles translate.placeholders into frozen regexps" do
      with_app(locales: {}, config: { "translate" => { "placeholders" => ['\{\{.*?\}\}', "%\\{\\w+\\}"] } }) do |root|
        patterns = config_for(root).placeholders

        expect(patterns).to eq([/\{\{.*?\}\}/m, /%\{\w+\}/m])
        expect(patterns).to be_frozen
        expect(patterns).to all(be_frozen)
      end
    end

    it "raises an actionable error for an invalid pattern" do
      config = described_class.new(root_path: Dir.pwd, data: { "translate" => { "placeholders" => ["{{("] } })

      expect { config.placeholders }.to raise_error(Locallingo::Error, /translate\.placeholders.*"\{\{\("/)
    end

    it "lets a string pattern's . match a newline, as /m does" do
      config = described_class.new(root_path: Dir.pwd, data: { "translate" => { "placeholders" => ['\{\{.*?\}\}'] } })

      expect("{{ a\nb }}"[config.placeholders.first]).to eq("{{ a\nb }}")
    end

    it "raises an actionable error for a pattern that is not a string" do
      [{ "a" => "b" }, 5, nil].each do |pattern|
        config = described_class.new(root_path: Dir.pwd, data: { "translate" => { "placeholders" => [pattern] } })

        expect { config.placeholders }
          .to raise_error(Locallingo::Error, /translate\.placeholders.*expected a regex string/)
      end
    end
  end

  it "deep-merges a package override onto defaults" do
    raw = <<~YAML
      defaults:
        target_locales: [de, sv]
        context: "the whole app"
        quality:
          model: gpt-4o-mini
          british_spellings: false
      packages:
        - path: engines/billing
          context: "the billing engine"
          target_locales: [de]
          quality:
            british_spellings: true
    YAML

    with_app(locales: {}, raw_config: raw) do |root|
      default = config_for(root)
      pkg = config_for(root, package: "engines/billing")

      expect(default.context).to eq("the whole app")
      expect(pkg.context).to eq("the billing engine")
      expect(pkg.target_locales).to eq(%w[de])
      # deep merge keeps sibling quality keys from defaults
      expect(pkg.quality_model).to eq("gpt-4o-mini")
      expect(pkg.british_spellings?).to be(true)
      # package path scopes locales_dir under the package
      expect(pkg.locales_dir).to end_with("engines/billing/config/locales")
    end
  end

  it "evaluates ERB so ENV values resolve" do
    raw = <<~YAML
      defaults:
        provider: <%= ENV.fetch("LL_TEST_PROVIDER", "openai") %>
    YAML
    with_app(locales: {}, raw_config: raw) do |root|
      allow(ENV).to receive(:fetch).and_call_original
      allow(ENV).to receive(:fetch).with("LL_TEST_PROVIDER", "openai").and_return("anthropic")
      expect(config_for(root).provider).to eq(:anthropic)
    end
  end

  it "resolves constants in ERB from the top level, as the app sees them" do
    # An app's own `Settings` (the config gem's, say), not Locallingo::Settings.
    stub_const("Settings", double(llm_provider: "anthropic"))
    raw = <<~YAML
      defaults:
        provider: <%= Settings.llm_provider %>
    YAML

    expect(described_class.parse(raw, root_path: "/app").provider).to eq(:anthropic)
  end

  describe ".parse" do
    let(:yaml) do
      <<~YAML
        defaults:
          target_locales: [de]
          provider: <%= "anthropic" %>
        packages:
          - path: engines/billing
            context: "the billing engine"
      YAML
    end

    it "resolves YAML text like a config file, ERB and shipped defaults included" do
      config = described_class.parse(yaml, root_path: "/app")

      expect(config.target_locales).to eq(%w[de])
      expect(config.provider).to eq(:anthropic)
      expect(config.batch_size).to eq(20)
      expect(config.locales_dir).to eq("/app/config/locales")
    end

    it "applies a package entry from the text" do
      config = described_class.parse(yaml, root_path: "/app", package: "engines/billing")

      expect(config.context).to eq("the billing engine")
      expect(config.locales_dir).to eq("/app/engines/billing/config/locales")
    end

    it "ignores the config file under root_path" do
      with_app(locales: {}, config: { "target_locales" => %w[fr] }) do |root|
        expect(described_class.parse(yaml, root_path: root).target_locales).to eq(%w[de])
      end
    end

    it "names the text when a package is missing" do
      expect { described_class.parse(yaml, root_path: "/app", package: "nope") }
        .to raise_error(Locallingo::Error, /No package "nope" in the given YAML/)
    end
  end

  it "raises for an unknown package" do
    with_app(locales: {}, config: {}) do |root|
      expect { config_for(root, package: "nope").target_locales }
        .to raise_error(Locallingo::Error, /No package/)
    end
  end

  describe "#language_guide" do
    it "reads inline guidance text" do
      raw = <<~YAML
        defaults:
          language_guides:
            de: "Use formal Sie."
      YAML
      with_app(locales: {}, raw_config: raw) do |root|
        expect(config_for(root).language_guide("de")).to eq("Use formal Sie.")
      end
    end

    it "reads guidance from a file: path relative to base_path" do
      with_app(locales: {}, raw_config: "defaults:\n  language_guides:\n    de:\n      file: guides/de.md\n") do |root|
        FileUtils.mkdir_p(File.join(root, "guides"))
        File.write(File.join(root, "guides", "de.md"), "German rules here")
        expect(config_for(root).language_guide("de")).to eq("German rules here")
      end
    end
  end

  describe "#quality_sample_size" do
    it "defaults to 100" do
      with_app(locales: {}, config: {}) do |root|
        expect(config_for(root).quality_sample_size).to eq(100)
      end
    end

    it "reads quality.sample_size" do
      with_app(locales: {}, config: { "quality" => { "sample_size" => 250 } }) do |root|
        expect(config_for(root).quality_sample_size).to eq(250)
      end
    end
  end

  describe "#strict_types" do
    it "returns the configured symbols per tier" do
      with_app(locales: {}, config: {}) do |root|
        config = config_for(root)
        expect(config.strict_types(:strict)).to eq(%i[missing outdated state_format state_drift])
        expect(config.strict_types(:strict_all)).to eq(%i[missing outdated duplicate_value state_format state_drift])
      end
    end
  end

  describe "#glossary" do
    it "returns String and Hash entries as configured" do
      glossary = { "Acme" => "the product", "order line" => { "targets" => { "fr" => "ligne de commande" } } }
      config = described_class.new(root_path: Dir.pwd, data: { "glossary" => glossary })

      expect(config.glossary).to eq(glossary)
    end

    it "raises Locallingo::Error on a malformed Hash entry" do
      config = described_class.new(root_path: Dir.pwd, data: { "glossary" => { "order line" => { "targets" => [] } } })

      expect { config.glossary }.to raise_error(Locallingo::Error, /glossary: "order line" targets/)
    end
  end
end
