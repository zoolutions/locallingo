# frozen_string_literal: true

require "spec_helper"

RSpec.describe Locallingo::Manager do
  describe "#validate" do
    it "reports missing target keys" do
      with_app(
        config: { "target_locales" => %w[de] },
        locales: {
          "en" => { "greeting" => { "hi" => "Hello", "bye" => "Goodbye" } },
          "de" => { "greeting" => { "hi" => "Hallo" } }
        }
      ) do |root|
        violations = described_class.new(config: config_for(root)).validate
        expect(violations).to include(a_hash_including(type: :missing, locale: "de", key: "greeting.bye"))
      end
    end

    context "with the duplicate_values validator enabled" do
      it "reports a view-scoped key duplicating an AR attribute value" do
        with_app(
          config: { "target_locales" => %w[de], "validators" => { "duplicate_values" => true } },
          locales: {
            "en" => {
              "activerecord" => { "attributes" => { "user" => { "name" => "Name" } } },
              "admin" => { "users" => { "index" => { "name_column" => "Name" } } }
            }
          }
        ) do |root|
          violations = described_class.new(config: config_for(root)).validate
          expect(violations).to include(
            a_hash_including(
              type: :duplicate_value,
              locale: "en",
              key: "admin.users.index.name_column",
              suggestion: a_string_including("activerecord.attributes.user.name")
            )
          )
        end
      end

      it "reports the configured source locale, not en" do
        with_app(
          config: {
            "source_locale" => "sv",
            "target_locales" => %w[de],
            "validators" => { "duplicate_values" => true }
          },
          locales: {
            "sv" => {
              "activerecord" => { "attributes" => { "user" => { "name" => "Namn" } } },
              "admin" => { "users" => { "index" => { "name_column" => "Namn" } } }
            }
          }
        ) do |root|
          violations = described_class.new(config: config_for(root)).validate
          expect(violations).to include(
            a_hash_including(type: :duplicate_value, locale: "sv", key: "admin.users.index.name_column")
          )
        end
      end

      it "does not flag when no duplication exists" do
        with_app(
          config: { "target_locales" => %w[de], "validators" => { "duplicate_values" => true } },
          locales: {
            "en" => {
              "activerecord" => { "attributes" => { "user" => { "name" => "Name" } } },
              "admin" => { "users" => { "index" => { "title" => "User Index" } } }
            }
          }
        ) do |root|
          violations = described_class.new(config: config_for(root)).validate
          expect(violations.select { |v| v[:type] == :duplicate_value }).to be_empty
        end
      end
    end

    it "does not run duplicate_values when disabled (default)" do
      with_app(
        config: { "target_locales" => %w[de] },
        locales: {
          "en" => {
            "activerecord" => { "attributes" => { "user" => { "name" => "Name" } } },
            "admin" => { "users" => { "index" => { "name_column" => "Name" } } }
          }
        }
      ) do |root|
        violations = described_class.new(config: config_for(root)).validate
        expect(violations.select { |v| v[:type] == :duplicate_value }).to be_empty
      end
    end
  end

  describe "#status" do
    it "counts missing and outdated keys per locale" do
      with_app(
        config: { "target_locales" => %w[de] },
        locales: {
          "en" => { "greeting" => { "hi" => "Hello", "bye" => "Bye" } },
          "de" => { "greeting" => { "hi" => "Hallo" } }
        }
      ) do |root|
        status = described_class.new(config: config_for(root)).status
        expect(status["de"]).to include(total_keys: 2, translated: 1, missing: 1)
      end
    end
  end

  describe "#translate!" do
    it "translates missing keys via the provider and writes them to the locale file" do
      with_app(
        config: { "target_locales" => %w[de] },
        locales: {
          "en" => { "greeting" => { "hi" => "Hello", "bye" => "Goodbye" } },
          "de" => { "greeting" => { "hi" => "Hallo" } }
        }
      ) do |root|
        # payload arrives as { "greeting.bye" => "Goodbye" }
        stub_llm_chat { |payload:, **| payload.transform_values { |v| "DE:#{v}" } }

        config = config_for(root)
        described_class.new(config:).translate!(locale: "de")

        de = YAML.load_file(File.join(root, "config/locales/greeting.de.yml"))
        expect(de.dig("de", "greeting", "bye")).to eq("DE:Goodbye")
        expect(de.dig("de", "greeting", "hi")).to eq("Hallo") # untouched
      end
    end

    it "records state so a re-run has nothing to translate" do
      with_app(
        config: { "target_locales" => %w[de] },
        locales: {
          "en" => { "greeting" => { "hi" => "Hello" } },
          "de" => {}
        }
      ) do |root|
        stub_llm_chat { |payload:, **| payload.transform_values { |v| "DE:#{v}" } }
        config = config_for(root)
        described_class.new(config:).translate!(locale: "de")

        status = described_class.new(config: config_for(root)).status
        expect(status["de"][:missing]).to eq(0)
      end
    end

    it "raises when credentials are missing" do
      with_app(config: { "target_locales" => %w[de] }, locales: { "en" => { "g" => { "h" => "Hi" } } }) do |root|
        stub_llm_missing_credentials
        expect { described_class.new(config: config_for(root)).translate!(locale: "de") }
          .to raise_error(Locallingo::MissingCredentialsError)
      end
    end
  end

  describe "#translate! with unparseable or failing replies" do
    let(:keys) { %w[a b c d e f g h] }
    let(:locales) { { "en" => { "g" => keys.to_h { |k| [k, "Text #{k}"] } } } }

    before { stub_const("Locallingo::BatchTranslator::BASE_SLEEP_DURATION", 0) }

    def de_values(root)
      file = File.join(root, "config/locales/g.de.yml")
      File.exist?(file) ? YAML.load_file(file).dig("de", "g") : {}
    end

    it "fails only the key whose reply cannot be parsed, writes the rest, and returns the failures" do
      with_app(config: { "target_locales" => %w[de], "translate" => { "batch_size" => 20 } }, locales:) do |root|
        calls = []
        stub_llm_chat do |payload:, **|
          calls << payload.keys
          raise JSON::ParserError, "unexpected token" if payload.key?("g.c")

          payload.transform_values { |v| "DE:#{v}" }
        end

        failed = described_class.new(config: config_for(root)).translate!(locale: "de")

        expect(failed).to eq("de" => ["g.c"])
        expect(de_values(root).keys).to match_array(keys - ["c"])
        # 8 → 4 → 2 → 1: one call per level for each half, never the same payload twice.
        expect(calls.size).to eq(7)
        expect(calls.uniq.size).to eq(calls.size)
      end
    end

    describe "a permanent provider error" do
      let(:error) { RubyLLM::PaymentRequiredError.new("credit balance is too low") }
      let(:config) { { "target_locales" => %w[de fr], "translate" => { "batch_size" => 3 } } }
      let(:calls) { [] }

      before do
        require "ruby_llm"
        stub_llm_chat do |payload:, **|
          calls << payload.keys
          raise error if payload.key?("g.d")

          payload.transform_values { |v| "DE:#{v}" }
        end
      end

      it "writes the finished batches and their state, then raises before any other request" do
        with_app(config:, locales:) do |root|
          write_state(root, "g.de.json", "g.gone" => { "source_hash" => "1", "target_hash" => "2" })
          manager = described_class.new(config: config_for(root))

          expect { manager.translate! }.to raise_error(error)

          expect(calls).to eq([%w[g.a g.b g.c], %w[g.d g.e g.f]])
          expect(de_values(root)).to eq(%w[a b c].to_h { |k| [k, "DE:Text #{k}"] })
          expect(read_state(root, "g.de.json").keys).to match_array(%w[g.a g.b g.c])
          expect(manager.state_changes["de"].pruned).to eq(["g.gone"])
          expect(Dir.glob(File.join(root, "**", "g.fr.*"))).to be_empty
        end
      end

      it "continues with the keys that are left on the next run" do
        with_app(config: config.merge("target_locales" => %w[de]), locales:) do |root|
          expect { described_class.new(config: config_for(root)).translate! }.to raise_error(error)
          calls.clear
          stub_llm_chat do |payload:, **|
            calls << payload.keys
            payload.transform_values { |v| "DE:#{v}" }
          end

          expect(described_class.new(config: config_for(root)).translate!).to eq("de" => [])
          expect(calls.flatten).to eq(%w[g.d g.e g.f g.g g.h])
        end
      end

      it "writes the finished batches when the run is interrupted too" do
        with_app(config:, locales:) do |root|
          stub_llm_chat do |payload:, **|
            raise Interrupt if payload.key?("g.d")

            payload.transform_values { |v| "DE:#{v}" }
          end

          expect { described_class.new(config: config_for(root)).translate! }.to raise_error(Interrupt)
          expect(de_values(root).keys).to eq(%w[a b c])
          expect(read_state(root, "g.de.json").keys).to eq(%w[g.a g.b g.c])
        end
      end

      it "writes nothing on a dry run" do
        with_app(config:, locales:) do |root|
          expect { described_class.new(config: config_for(root), dry_run: true).translate! }.to raise_error(error)

          expect(de_values(root)).to eq({})
          expect(Dir.glob(File.join(root, ".i18n-state", "*.json"))).to be_empty
        end
      end
    end

    it "returns an empty failure list for a locale with nothing to translate" do
      with_app(config: { "target_locales" => %w[de] },
               locales: { "en" => { "g" => { "a" => "A" } }, "de" => { "g" => { "a" => "A-de" } } }) do |root|
        stub_llm_chat { |**| raise "must not be called" }

        expect(described_class.new(config: config_for(root)).translate!).to eq("de" => [])
      end
    end

    it "asks the model to escape double quotes and keep typographic quotes" do
      with_app(config: { "target_locales" => %w[de] }, locales: { "en" => { "g" => { "a" => "A" } } }) do |root|
        prompt = nil
        stub_llm_chat do |payload:, instructions:, **|
          prompt = instructions
          payload.transform_values { |v| "DE:#{v}" }
        end

        described_class.new(config: config_for(root)).translate!(locale: "de")

        expect(prompt).to include('\\"')
        expect(prompt).to include("“ ” „ ‚ « »")
      end
    end
  end

  describe "#translate! prompt" do
    { "de" => "German", "it" => "Italian", "sv" => "Swedish" }.each do |locale, language|
      it "asks for idiomatic #{language} rather than a word-for-word translation" do
        with_app(config: { "target_locales" => [locale] }, locales: { "en" => { "g" => { "a" => "A" } } }) do |root|
          prompt = nil
          stub_llm_chat do |payload:, instructions:, **|
            prompt = instructions
            payload.transform_values { |v| "#{locale}:#{v}" }
          end

          described_class.new(config: config_for(root)).translate!(locale:)

          expect(prompt).to include("from English into natural, idiomatic #{language}")
          expect(prompt).to include("native #{language} speaker")
          expect(prompt).to include("not word for word")
          expect(prompt).to include("Avoid calques")
          expect(prompt).to include("Never add, drop or change information")
          expect(prompt).to include("Terminology and any language guide below take precedence")
          expect(prompt).not_to include("formal business language")
        end
      end
    end
  end

  describe "#run_after_translate_hooks" do
    it "runs each hook from the app root without changing the process cwd" do
      with_app(config: { "after_translate" => ["pwd > hook-cwd.txt"] }, locales: { "en" => {} }) do |root|
        allow(Dir).to receive(:chdir).and_call_original

        described_class.new(config: config_for(root)).run_after_translate_hooks

        expect(File.read(File.join(root, "hook-cwd.txt")).strip).to eq(File.realpath(root))
        expect(Dir).not_to have_received(:chdir)
      end
    end

    it "returns the hooks that failed or could not start, and runs the ones after them" do
      hooks = ["exit 3", "no-such-command-here", "touch ran"]
      with_app(config: { "after_translate" => hooks }, locales: { "en" => {} }) do |root|
        expect(described_class.new(config: config_for(root)).run_after_translate_hooks).to eq(hooks.first(2))
        expect(File).to exist(File.join(root, "ran"))
      end
    end
  end

  describe "#translate! input it cannot use" do
    let(:locales) { { "en" => { "g" => { "a" => "Hi", "b" => "Bye" } } } }

    it "raises on a force key the source locale does not have, before any request" do
      stub_llm_chat { |**| raise "no request expected" }
      with_app(locales:) do |root|
        expect { described_class.new(config: config_for(root)).translate!(force_keys: %w[g.a g.typo]) }
          .to raise_error(Locallingo::Error, /not found in en: g\.typo/)
      end
    end

    it "raises on an exceptions file it cannot read, instead of translating the keys it excludes" do
      stub_llm_chat { |**| raise "no request expected" }
      with_app(locales:) do |root|
        dir = File.join(root, ".i18n-state", "exceptions")
        FileUtils.mkdir_p(dir)
        File.write(File.join(dir, "de.yml"), "de: [")

        expect { described_class.new(config: config_for(root)).translate! }
          .to raise_error(Locallingo::Error, /exceptions file .*de\.yml/)

        FileUtils.rm_r(dir)
        File.write(dir, "") # a path that cannot be looked into is not a missing file
        expect { described_class.new(config: config_for(root)).translate! }.to raise_error(Locallingo::Error, /de\.yml/)

        stub_llm_chat { |payload:, **| payload } # force does not use the file
        expect(described_class.new(config: config_for(root)).translate!(force: true)).to eq("de" => [])
      end
    end
  end

  describe "#source_hash" do
    it "is stable across calls and changes when source changes" do
      with_app(config: {}, locales: { "en" => { "g" => { "h" => "Hi" } } }) do |root|
        first = described_class.new(config: config_for(root)).source_hash
        again = described_class.new(config: config_for(root)).source_hash
        expect(first).to eq(again)

        File.write(
          File.join(root, "config/locales/g.en.yml"),
          { "en" => { "g" => { "h" => "Changed" } } }.to_yaml
        )
        expect(described_class.new(config: config_for(root)).source_hash).not_to eq(first)
      end
    end
  end

  describe "#sync_state! state preservation" do
    it "preserves target_hash and manual while refreshing source_hash" do
      with_app(
        config: { "target_locales" => %w[de] },
        locales: {
          "en" => { "greeting" => { "hi" => "Hello" } },
          "de" => { "greeting" => { "hi" => "Hallo" } }
        }
      ) do |root|
        write_state(root, "greeting.de.json",
                    "greeting.hi" => {
                      "source_hash" => "stale000", "target_hash" => "cafecafe", "manual" => true
                    })

        described_class.new(config: config_for(root)).sync_state!

        entry = read_state(root, "greeting.de.json").fetch("greeting.hi")
        expect(entry["source_hash"]).to eq(Locallingo::StateStore.hash("Hello"))
        expect(entry["target_hash"]).to eq("cafecafe") # untouched, not recomputed
        expect(entry["manual"]).to be(true)
      end
    end

    it "backfills a missing target_hash from the current value without inventing manual" do
      with_app(
        config: { "target_locales" => %w[de] },
        locales: {
          "en" => { "greeting" => { "hi" => "Hello" } },
          "de" => { "greeting" => { "hi" => "Hallo" } }
        }
      ) do |root|
        write_state(root, "greeting.de.json", "greeting.hi" => { "source_hash" => "stale000" })

        described_class.new(config: config_for(root)).sync_state!

        entry = read_state(root, "greeting.de.json").fetch("greeting.hi")
        expect(entry).to eq(
          "source_hash" => Locallingo::StateStore.hash("Hello"),
          "target_hash" => Locallingo::StateStore.hash("Hallo")
        )
      end
    end

    it "records a full entry for keys with no state at all" do
      with_app(
        config: { "target_locales" => %w[de] },
        locales: {
          "en" => { "greeting" => { "hi" => "Hello" } },
          "de" => { "greeting" => { "hi" => "Hallo" } }
        }
      ) do |root|
        described_class.new(config: config_for(root)).sync_state!

        entry = read_state(root, "greeting.de.json").fetch("greeting.hi")
        expect(entry).to eq(
          "source_hash" => Locallingo::StateStore.hash("Hello"),
          "target_hash" => Locallingo::StateStore.hash("Hallo")
        )
      end
    end

    it "still prunes entries for keys no longer in the target files" do
      with_app(
        config: { "target_locales" => %w[de] },
        locales: {
          "en" => { "greeting" => { "hi" => "Hello" } },
          "de" => { "greeting" => { "hi" => "Hallo" } }
        }
      ) do |root|
        write_state(root, "greeting.de.json",
                    "greeting.hi" => { "source_hash" => "stale000" },
                    "greeting.gone" => { "source_hash" => "dead0000", "manual" => true })

        described_class.new(config: config_for(root)).sync_state!

        expect(read_state(root, "greeting.de.json").keys).to eq(["greeting.hi"])
      end
    end
  end

  describe "#translate! and manual keys" do
    let(:manual_locales) do
      {
        "en" => { "greeting" => { "hi" => "Hello", "bye" => "Goodbye" } },
        "de" => { "greeting" => { "hi" => "Hallo", "bye" => "Tschau" } }
      }
    end
    let(:manual_state) do
      {
        "source_hash" => "stale000",
        "target_hash" => Locallingo::StateStore.hash("Hallo"),
        "manual" => true
      }
    end

    it "skips a manual key named via force_keys and warns about --include-manual" do
      with_app(config: { "target_locales" => %w[de] }, locales: manual_locales) do |root|
        write_state(root, "greeting.de.json", "greeting.hi" => manual_state)
        stub_llm_chat { |payload:, **| payload.transform_values { |v| "DE:#{v}" } }

        expect do
          described_class.new(config: config_for(root)).translate!(locale: "de", force_keys: ["greeting.hi"])
        end.to output(/greeting\.hi.*--include-manual/m).to_stderr

        de = YAML.load_file(File.join(root, "config/locales/greeting.de.yml"))
        expect(de.dig("de", "greeting", "hi")).to eq("Hallo")
        expect(read_state(root, "greeting.de.json").fetch("greeting.hi")).to eq(manual_state)
      end
    end

    it "reports 'would skip' and writes nothing on a dry run" do
      with_app(config: { "target_locales" => %w[de] }, locales: manual_locales) do |root|
        write_state(root, "greeting.de.json", "greeting.hi" => manual_state)
        stub_llm_chat { |payload:, **| payload.transform_values { |v| "DE:#{v}" } }

        expect do
          described_class.new(config: config_for(root), dry_run: true)
                         .translate!(locale: "de", force_keys: ["greeting.hi"])
        end.to output(/would skip manual \(hand-edited\) key greeting\.hi/).to_stderr

        de = YAML.load_file(File.join(root, "config/locales/greeting.de.yml"))
        expect(de.dig("de", "greeting", "hi")).to eq("Hallo")
        expect(read_state(root, "greeting.de.json").fetch("greeting.hi")).to eq(manual_state)
      end
    end

    it "reports 'would overwrite' under include_manual on a dry run" do
      with_app(config: { "target_locales" => %w[de] }, locales: manual_locales) do |root|
        write_state(root, "greeting.de.json", "greeting.hi" => manual_state)
        stub_llm_chat { |payload:, **| payload.transform_values { |v| "DE:#{v}" } }

        expect do
          described_class.new(config: config_for(root), dry_run: true)
                         .translate!(locale: "de", force_keys: ["greeting.hi"], include_manual: true)
        end.to output(/would overwrite manual \(hand-edited\) key greeting\.hi/).to_stderr

        de = YAML.load_file(File.join(root, "config/locales/greeting.de.yml"))
        expect(de.dig("de", "greeting", "hi")).to eq("Hallo")
      end
    end

    it "translates nothing else when every named force_key is manual" do
      locales = manual_locales.merge("en" => { "greeting" => { "hi" => "Hello", "bye" => "Goodbye", "new" => "New" } })
      with_app(config: { "target_locales" => %w[de] }, locales:) do |root|
        write_state(root, "greeting.de.json", "greeting.hi" => manual_state)
        payloads = []
        stub_llm_chat do |payload:, **|
          payloads << payload
          payload.transform_values { |v| "DE:#{v}" }
        end

        expect do
          described_class.new(config: config_for(root)).translate!(locale: "de", force_keys: ["greeting.hi"])
        end.to output(/greeting\.hi/).to_stderr

        expect(payloads).to be_empty
        de = YAML.load_file(File.join(root, "config/locales/greeting.de.yml"))
        expect(de.dig("de", "greeting")).not_to have_key("new")
      end
    end

    it "still translates a non-manual force_key named alongside a manual one" do
      with_app(config: { "target_locales" => %w[de] }, locales: manual_locales) do |root|
        write_state(root, "greeting.de.json", "greeting.hi" => manual_state)
        stub_llm_chat { |payload:, **| payload.transform_values { |v| "DE:#{v}" } }

        expect do
          described_class.new(config: config_for(root))
                         .translate!(locale: "de", force_keys: %w[greeting.hi greeting.bye])
        end.to output(/greeting\.hi/).to_stderr

        de = YAML.load_file(File.join(root, "config/locales/greeting.de.yml"))
        expect(de.dig("de", "greeting", "hi")).to eq("Hallo")
        expect(de.dig("de", "greeting", "bye")).to eq("DE:Goodbye")
      end
    end

    it "retranslates a manual force_key with include_manual, keeping the manual flag and warning" do
      with_app(config: { "target_locales" => %w[de] }, locales: manual_locales) do |root|
        write_state(root, "greeting.de.json", "greeting.hi" => manual_state)
        stub_llm_chat { |payload:, **| payload.transform_values { |v| "DE:#{v}" } }

        expect do
          described_class.new(config: config_for(root))
                         .translate!(locale: "de", force_keys: ["greeting.hi"], include_manual: true)
        end.to output(/overwr.*greeting\.hi/mi).to_stderr

        de = YAML.load_file(File.join(root, "config/locales/greeting.de.yml"))
        expect(de.dig("de", "greeting", "hi")).to eq("DE:Hello")

        entry = read_state(root, "greeting.de.json").fetch("greeting.hi")
        expect(entry["source_hash"]).to eq(Locallingo::StateStore.hash("Hello"))
        expect(entry["target_hash"]).to eq(Locallingo::StateStore.hash("DE:Hello"))
        expect(entry["manual"]).to be(true)
      end
    end

    it "does not let include_manual leak into --force" do
      with_app(config: { "target_locales" => %w[de] }, locales: manual_locales) do |root|
        write_state(root, "greeting.de.json", "greeting.hi" => manual_state)
        stub_llm_chat { |payload:, **| payload.transform_values { |v| "DE:#{v}" } }

        described_class.new(config: config_for(root)).translate!(locale: "de", force: true, include_manual: true)

        de = YAML.load_file(File.join(root, "config/locales/greeting.de.yml"))
        expect(de.dig("de", "greeting", "hi")).to eq("Hallo")
      end
    end

    it "skips manual keys under --force" do
      with_app(
        config: { "target_locales" => %w[de] },
        locales: {
          "en" => { "greeting" => { "hi" => "Hello", "bye" => "Goodbye" } },
          "de" => { "greeting" => { "hi" => "Hallo", "bye" => "Tschau" } }
        }
      ) do |root|
        write_state(root, "greeting.de.json",
                    "greeting.hi" => {
                      "source_hash" => Locallingo::StateStore.hash("Hello"),
                      "target_hash" => Locallingo::StateStore.hash("Hallo"),
                      "manual" => true
                    })
        stub_llm_chat { |payload:, **| payload.transform_values { |v| "DE:#{v}" } }

        described_class.new(config: config_for(root)).translate!(locale: "de", force: true)

        de = YAML.load_file(File.join(root, "config/locales/greeting.de.yml"))
        expect(de.dig("de", "greeting", "hi")).to eq("Hallo") # protected
        expect(de.dig("de", "greeting", "bye")).to eq("DE:Goodbye")
        expect(read_state(root, "greeting.de.json").dig("greeting.hi", "manual")).to be(true)
      end
    end
  end

  describe "#accept_edits!" do
    let(:matrix_locales) do
      {
        "en" => { "g" => { "machine" => "M", "edited" => "E", "bare" => "B", "fresh" => "F" } },
        "de" => { "g" => { "machine" => "M-de", "edited" => "E-de", "bare" => "B-de", "fresh" => "F-de" } }
      }
    end

    def seed_matrix_state(root)
      write_state(root, "g.de.json",
                  "g.machine" => {
                    "source_hash" => Locallingo::StateStore.hash("M"),
                    "target_hash" => Locallingo::StateStore.hash("M-de")
                  },
                  "g.edited" => {
                    "source_hash" => Locallingo::StateStore.hash("E"),
                    "target_hash" => "00000000"
                  },
                  "g.bare" => { "source_hash" => Locallingo::StateStore.hash("B") })
    end

    it "unscoped accepts only hand-edited (drifted) keys" do
      with_app(config: { "target_locales" => %w[de] }, locales: matrix_locales) do |root|
        seed_matrix_state(root)

        described_class.new(config: config_for(root)).accept_edits!

        state = read_state(root, "g.de.json")
        expect(state.dig("g.edited", "manual")).to be(true)
        expect(state.dig("g.edited", "target_hash")).to eq(Locallingo::StateStore.hash("E-de"))
        expect(state.fetch("g.machine")).not_to have_key("manual")
        expect(state.fetch("g.bare")).to eq("source_hash" => Locallingo::StateStore.hash("B"))
        expect(state).not_to have_key("g.fresh")
      end
    end

    it "with keys: stamps exactly the named keys and leaves other namespaces byte-identical" do
      with_app(
        config: { "target_locales" => %w[de] },
        locales: {
          "en" => { "g" => { "hi" => "Hello" }, "admin" => { "title" => "Admin" } },
          "de" => { "g" => { "hi" => "Hallo-edited" }, "admin" => { "title" => "Verwaltung" } }
        }
      ) do |root|
        write_state(root, "g.de.json",
                    "g.hi" => { "source_hash" => Locallingo::StateStore.hash("Hello"),
                                "target_hash" => "deadbeef" })
        write_state(root, "admin.de.json",
                    "admin.title" => { "source_hash" => Locallingo::StateStore.hash("Admin"),
                                       "target_hash" => "cafebabe" })
        admin_before = File.read(File.join(root, ".i18n-state", "admin.de.json"))

        described_class.new(config: config_for(root)).accept_edits!(keys: ["g.hi"])

        expect(read_state(root, "g.de.json").fetch("g.hi")).to eq(
          "source_hash" => Locallingo::StateStore.hash("Hello"),
          "target_hash" => Locallingo::StateStore.hash("Hallo-edited"),
          "manual" => true
        )
        expect(File.read(File.join(root, ".i18n-state", "admin.de.json"))).to eq(admin_before)
      end
    end

    it "with keys: raises for a key present in no locale" do
      with_app(config: { "target_locales" => %w[de] }, locales: matrix_locales) do |root|
        seed_matrix_state(root)

        expect { described_class.new(config: config_for(root)).accept_edits!(keys: ["g.nope"]) }
          .to raise_error(Locallingo::Error, /g\.nope/)
      end
    end

    it "with all: true stamps every translated key" do
      with_app(config: { "target_locales" => %w[de] }, locales: matrix_locales) do |root|
        seed_matrix_state(root)

        described_class.new(config: config_for(root)).accept_edits!(all: true)

        state = read_state(root, "g.de.json")
        expect(state.keys).to match_array(%w[g.machine g.edited g.bare g.fresh])
        expect(state.values).to all(include("manual" => true))
      end
    end
  end

  describe "validator suggestions" do
    it "tells the operator to hand-update outdated manual keys instead of force-translating" do
      with_app(
        config: { "target_locales" => %w[de], "validators" => { "manual_edits" => true } },
        locales: {
          "en" => { "g" => { "hi" => "Hello" } },
          "de" => { "g" => { "hi" => "Hallo" } }
        }
      ) do |root|
        write_state(root, "g.de.json",
                    "g.hi" => {
                      "source_hash" => "stale000",
                      "target_hash" => Locallingo::StateStore.hash("Hallo"),
                      "manual" => true
                    })

        violations = described_class.new(config: config_for(root)).validate
        outdated = violations.find { |v| v[:type] == :outdated }
        expect(outdated[:suggestion]).to include("by hand")
        expect(outdated[:suggestion]).to include("accept-edits --locale de --key g.hi")
      end
    end

    it "keeps the force-key suggestion for outdated non-manual keys" do
      with_app(
        config: { "target_locales" => %w[de] },
        locales: {
          "en" => { "g" => { "hi" => "Hello" } },
          "de" => { "g" => { "hi" => "Hallo" } }
        }
      ) do |root|
        write_state(root, "g.de.json", "g.hi" => { "source_hash" => "stale000" })

        violations = described_class.new(config: config_for(root)).validate
        outdated = violations.find { |v| v[:type] == :outdated }
        expect(outdated[:suggestion]).to include("translate --locale de --force-key g.hi")
      end
    end

    it "suggests a key-scoped accept-edits for hand-edited values" do
      with_app(
        config: { "target_locales" => %w[de], "validators" => { "manual_edits" => true } },
        locales: {
          "en" => { "g" => { "hi" => "Hello" } },
          "de" => { "g" => { "hi" => "Hallo edited" } }
        }
      ) do |root|
        write_state(root, "g.de.json",
                    "g.hi" => {
                      "source_hash" => Locallingo::StateStore.hash("Hello"),
                      "target_hash" => "00000000"
                    })

        violations = described_class.new(config: config_for(root)).validate
        manual_edit = violations.find { |v| v[:type] == :manual_edit }
        expect(manual_edit[:suggestion]).to include("accept-edits --locale de --key g.hi")
      end
    end
  end

  describe "#sync_state! then outdated detection" do
    it "flags a key as outdated after its source changes" do
      with_app(
        config: { "target_locales" => %w[de] },
        locales: {
          "en" => { "greeting" => { "hi" => "Hello" } },
          "de" => { "greeting" => { "hi" => "Hallo" } }
        }
      ) do |root|
        config = config_for(root)
        described_class.new(config:).sync_state!

        # Change the English source after state was recorded.
        File.write(
          File.join(root, "config/locales/greeting.en.yml"),
          { "en" => { "greeting" => { "hi" => "Hi there" } } }.to_yaml
        )

        violations = described_class.new(config: config_for(root)).validate
        expect(violations).to include(a_hash_including(type: :outdated, locale: "de", key: "greeting.hi"))
      end
    end
  end

  describe "#sync_state! pruning" do
    let(:locales) do
      { "en" => { "greeting" => { "hi" => "Hello" } }, "de" => { "greeting" => { "hi" => "Hallo" } } }
    end

    def seed(root)
      write_state(root, "greeting.en.json", "greeting.hi" => { "source_hash" => "1" },
                                            "greeting.old" => { "source_hash" => "2" })
      write_state(root, "greeting.de.json",
                  "greeting.gone" => { "source_hash" => "dead0000", "target_hash" => "cafecafe", "manual" => true },
                  "greeting.hi" => { "source_hash" => "stale000", "target_hash" => "beefbeef", "manual" => true })
    end

    it "returns the pruned keys per locale with the synced state" do
      with_app(config: { "target_locales" => %w[de] }, locales:) do |root|
        seed(root)

        result = described_class.new(config: config_for(root)).sync_state!

        expect(result.pruned).to eq("de" => ["greeting.gone"])
        expect(result.state.transform_values(&:keys)).to eq("de" => ["greeting.hi"])
        expect(read_state(root, "greeting.de.json").fetch("greeting.hi"))
          .to include("target_hash" => "beefbeef", "manual" => true)
      end
    end

    it "returns the same list on a dry run and writes nothing" do
      with_app(config: { "target_locales" => %w[de] }, locales:) do |root|
        seed(root)
        state_dir = File.join(root, ".i18n-state")
        before = Dir.glob(File.join(state_dir, "*.json")).to_h { |f| [f, File.read(f)] }

        result = described_class.new(config: config_for(root), dry_run: true).sync_state!

        expect(result.pruned).to eq("de" => ["greeting.gone"])
        expect(result.state["de"].keys).to eq(["greeting.hi"])
        expect(Dir.glob(File.join(state_dir, "*.json")).to_h { |f| [f, File.read(f)] }).to eq(before)
      end
    end

    it "prunes nothing when state matches the files" do
      with_app(config: { "target_locales" => %w[de] }, locales:) do |root|
        expect(described_class.new(config: config_for(root)).sync_state!.pruned).to eq("de" => [])
      end
    end
  end

  describe "#normalize_state!" do
    let(:locales) { { "en" => { "greeting" => { "hi" => "Hello" } }, "de" => { "greeting" => { "hi" => "Hallo" } } } }

    def seed(root)
      write_state(root, "greeting.de.json", "greeting.hi" => { "source_hash" => "1", "manual" => true },
                                            "greeting.a" => { "source_hash" => "2" })
      write_state(root, "page.de.json", "page.a" => { "source_hash" => "3" })
    end

    it "rewrites the non-canonical files and keeps their content" do
      with_app(config: { "target_locales" => %w[de] }, locales:) do |root|
        seed(root)
        before = read_state(root, "greeting.de.json")

        result = described_class.new(config: config_for(root)).normalize_state!

        expect(result).to eq("en" => [], "de" => ["greeting.de.json"])
        expect(read_state(root, "greeting.de.json")).to eq(before)
        expect(read_state(root, "greeting.de.json").keys).to eq(%w[greeting.a greeting.hi])
        expect(read_state(root, "page.de.json")).to eq("page.a" => { "source_hash" => "3" })
      end
    end

    it "lists the files without writing on a dry run" do
      with_app(config: { "target_locales" => %w[de] }, locales:) do |root|
        seed(root)
        raw = File.read(File.join(root, ".i18n-state", "greeting.de.json"))

        expect(described_class.new(config: config_for(root), dry_run: true).normalize_state!)
          .to eq("en" => [], "de" => ["greeting.de.json"])
        expect(File.read(File.join(root, ".i18n-state", "greeting.de.json"))).to eq(raw)
      end
    end
  end

  describe "#validate with the state_format check" do
    let(:locales) { { "en" => { "greeting" => { "hi" => "Hello" } }, "de" => { "greeting" => { "hi" => "Hallo" } } } }

    it "reports each non-canonical state file and nothing after normalize" do
      with_app(config: { "target_locales" => %w[de] }, locales:) do |root|
        described_class.new(config: config_for(root)).sync_state!
        File.write(File.join(root, ".i18n-state", "greeting.de.json"),
                   JSON.generate(read_state(root, "greeting.de.json")))

        violations = described_class.new(config: config_for(root)).validate

        expect(violations).to eq([{ type: :state_format, locale: "de", key: "greeting.de.json",
                                    suggestion: "State file is not in canonical form. Run: lingo normalize" }])

        described_class.new(config: config_for(root)).normalize_state!
        expect(described_class.new(config: config_for(root)).validate).to eq([])
      end
    end

    it "is skipped when the validator is disabled" do
      with_app(config: { "target_locales" => %w[de], "validators" => { "state_format" => false } }, locales:) do |root|
        described_class.new(config: config_for(root)).sync_state!
        File.write(File.join(root, ".i18n-state", "greeting.de.json"),
                   JSON.generate(read_state(root, "greeting.de.json")))

        expect(described_class.new(config: config_for(root)).validate.map do |v|
          v[:type]
        end).not_to include(:state_format)
      end
    end
  end

  describe "a key in two state files" do
    it "fails the run naming both files instead of picking one" do
      with_app(config: { "target_locales" => %w[de] },
               locales: { "en" => { "greeting" => { "hi" => "Hello" } } }) do |root|
        write_state(root, "greeting.de.json", "greeting.hi" => { "source_hash" => "1" })
        write_state(root, "other.de.json", "greeting.hi" => { "source_hash" => "2" })

        expect { described_class.new(config: config_for(root)).sync_state! }
          .to raise_error(Locallingo::Error, /greeting\.hi.*greeting\.de\.json and other\.de\.json/)
      end
    end
  end

  describe "#translate! with a key in two state files of a later locale" do
    it "raises before any provider call or write" do
      with_app(config: { "target_locales" => %w[de fr], "after_translate" => [] },
               locales: { "en" => { "greeting" => { "hi" => "Hello" } } }) do |root|
        write_state(root, "greeting.fr.json", "greeting.hi" => { "source_hash" => "1" })
        write_state(root, "other.fr.json", "greeting.hi" => { "source_hash" => "2" })
        calls = []
        stub_llm_chat do |payload:, **|
          calls << payload
          payload.transform_values { |v| "X:#{v}" }
        end

        expect { described_class.new(config: config_for(root), logger: Logger.new(nil)).translate! }
          .to raise_error(Locallingo::Error, /greeting\.hi/)
        expect(calls).to be_empty
        expect(File).not_to exist(File.join(root, "config/locales/greeting.de.yml"))
        expect(File).not_to exist(File.join(root, ".i18n-state/greeting.de.json"))
      end
    end
  end

  describe "#translate! moving a misplaced state key" do
    it "logs the move and keeps the entry's manual flag" do
      with_app(config: { "target_locales" => %w[de] },
               locales: { "en" => { "greeting" => { "hi" => "Hello", "bye" => "Bye" } },
                          "de" => { "greeting" => { "hi" => "Hallo" } } }) do |root|
        entry = { "source_hash" => Locallingo::StateStore.hash("Hello"), "target_hash" => "cafecafe", "manual" => true }
        write_state(root, "other.de.json", "greeting.hi" => entry)
        stub_llm_chat { |payload:, **| payload.transform_values { |v| "DE:#{v}" } }
        messages = []
        logger = Logger.new(nil)
        allow(logger).to receive(:info) { |message| messages << message }

        described_class.new(config: config_for(root), logger:).translate!(locale: "de")

        expect(read_state(root, "greeting.de.json").fetch("greeting.hi")).to eq(entry)
        expect(File).not_to exist(File.join(root, ".i18n-state", "other.de.json"))
        expect(messages).to include("  Moved state key greeting.hi from other.de.json to greeting.de.json")
      end
    end
  end

  describe "#translate! with glossary targets" do
    let(:config) do
      { "target_locales" => %w[de],
        "glossary" => { "order line" => { "targets" => { "de" => "Bestellposition" } } } }
    end
    let(:locales) { { "en" => { "orders" => { "add" => "Add an order line", "title" => "Orders" } } } }

    before { stub_const("Locallingo::BatchTranslator::BASE_SLEEP_DURATION", 0) }

    it "does not write a value missing its target and reports it failed with the reason" do
      with_app(config:, locales:) do |root|
        stub_llm_chat do |payload:, **|
          { "orders.add" => "Position hinzufügen", "orders.title" => "Bestellungen" }.slice(*payload.keys)
        end
        manager = described_class.new(config: config_for(root), logger: Logger.new(nil))

        failed = manager.translate!(locale: "de")

        de = YAML.load_file(File.join(root, "config/locales/orders.de.yml")).dig("de", "orders")
        expect(failed).to eq("de" => ["orders.add"])
        expect(de).to eq("title" => "Bestellungen")
        expect(manager.rejections).to eq("de" => { "orders.add" => { "glossary" => ["order line"] } })
        expect(read_state(root, "orders.de.json").keys).to eq(["orders.title"])
      end
    end

    it "writes a value that uses the target" do
      with_app(config:, locales:) do |root|
        stub_llm_chat do |payload:, **|
          { "orders.add" => "Bestellposition hinzufügen", "orders.title" => "Bestellungen" }.slice(*payload.keys)
        end
        manager = described_class.new(config: config_for(root), logger: Logger.new(nil))

        expect(manager.translate!(locale: "de")).to eq("de" => [])
        expect(manager.rejections).to eq("de" => {})
      end
    end
  end
end
