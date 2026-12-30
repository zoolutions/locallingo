# frozen_string_literal: true

require "spec_helper"

RSpec.describe Locallingo::CLI do
  # Run the CLI inside a tmp app, capturing stdout/stderr and the exit code.
  def run_cli(root, argv)
    out = StringIO.new
    err = StringIO.new
    code = 0
    # The CLI resolves its project from the process cwd (that is its contract); examples
    # run one at a time and the block form restores the cwd before the next one.
    Dir.chdir(root) do # rubocop:disable ThreadSafety/DirChdir
      original_out = $stdout
      original_err = $stderr
      $stdout = out
      $stderr = err
      begin
        described_class.start(argv)
      rescue SystemExit => e
        code = e.status
      ensure
        $stdout = original_out
        $stderr = original_err
      end
    end
    [out.string, err.string, code]
  end

  let(:locales) do
    {
      "en" => { "greeting" => { "hi" => "Hello", "bye" => "Goodbye" } },
      "de" => { "greeting" => { "hi" => "Hallo" } }
    }
  end

  describe "translate" do
    before { stub_const("Locallingo::BatchTranslator::BASE_SLEEP_DURATION", 0) }

    it "--force-key skips manual keys unless --include-manual is passed" do
      state = { "greeting.hi" => { "source_hash" => "stale000", "target_hash" => "abc", "manual" => true } }
      with_app(config: { "target_locales" => %w[de], "after_translate" => [] }, locales:) do |root|
        write_state(root, "greeting.de.json", state)
        stub_llm_chat { |payload:, **| payload.transform_values { |v| "DE:#{v}" } }

        _out, err, = run_cli(root, %w[translate --force-key greeting.hi])
        expect(err).to include("greeting.hi", "--include-manual")
        de = YAML.load_file(File.join(root, "config/locales/greeting.de.yml")).fetch("de").fetch("greeting")
        expect(de["hi"]).to eq("Hallo")
        expect(de).not_to have_key("bye") # no fallback to the missing keys

        _out, err, code = run_cli(root, %w[translate --force-key greeting.hi --include-manual])
        expect(code).to eq(0)
        expect(err).to include("greeting.hi")
        expect(YAML.load_file(File.join(root, "config/locales/greeting.de.yml")).dig("de", "greeting", "hi"))
          .to eq("DE:Hello")
        expect(read_state(root, "greeting.de.json").dig("greeting.hi", "manual")).to be(true)
      end
    end

    it "prints success and exits 0 when every key is translated" do
      with_app(config: { "target_locales" => %w[de], "after_translate" => [] }, locales:) do |root|
        stub_llm_chat { |payload:, **| payload.transform_values { |v| "DE:#{v}" } }

        out, _err, code = run_cli(root, %w[translate])

        expect(out).to include("✅ Translation complete!")
        expect(code).to eq(0)
      end
    end

    it "prints the failed count, still runs hooks, and exits 1 when keys fail" do
      with_app(config: { "target_locales" => %w[de], "after_translate" => ["touch hook-ran"] }, locales:) do |root|
        stub_llm_chat { |**| raise JSON::ParserError, "unexpected token" }

        out, _err, code = run_cli(root, %w[translate])

        expect(out).to include("⚠️ Translation finished: 1 key failed")
        expect(out).to include("greeting.bye")
        expect(out).not_to include("✅")
        expect(File).to exist(File.join(root, "hook-ran"))
        expect(code).to eq(1)
      end
    end

    it "names a failed hook and exits 1 instead of reporting success" do
      with_app(config: { "target_locales" => %w[de], "after_translate" => ["exit 3"] }, locales:) do |root|
        stub_llm_chat { |payload:, **| payload.transform_values { |v| "DE:#{v}" } }

        out, _err, code = run_cli(root, %w[translate])

        expect(out).to include("⚠️ Hook failed: exit 3")
        expect(out).not_to include("✅")
        expect(code).to eq(1)
      end
    end

    it "prints the glossary terms a failed key left out" do
      config = { "target_locales" => %w[de], "after_translate" => [],
                 "glossary" => { "goodbye" => { "targets" => { "de" => "Auf Wiedersehen" } } } }
      with_app(config:, locales:) do |root|
        stub_llm_chat { |payload:, **| payload.transform_values { "Tschüss" } }

        out, _err, code = run_cli(root, %w[translate])

        expect(out).to include("  - de: greeting.bye (glossary: goodbye)")
        expect(code).to eq(1)
      end
    end

    it "keeps the finished batches, runs the hooks, prints a permanent error once and exits 1" do
      require "ruby_llm"
      config = { "target_locales" => %w[de fr], "after_translate" => ["touch hook-ran"],
                 "translate" => { "batch_size" => 1 } }
      locales["de"]["greeting"].clear
      with_app(config:, locales:) do |root|
        stub_llm_chat do |payload:, **|
          raise RubyLLM::PaymentRequiredError, "credit balance is too low" if payload.key?("greeting.bye")

          payload.transform_values { |v| "DE:#{v}" }
        end

        out, err, code = run_cli(root, %w[translate -v])

        expect(code).to eq(1)
        expect(err.scan("credit balance is too low").size).to eq(1)
        expect(err).to include("❌ Provider error (RubyLLM::PaymentRequiredError): credit balance is too low")
        expect(out).not_to include("credit balance", "✅")
        expect(YAML.load_file(File.join(root, "config/locales/greeting.de.yml")).dig("de", "greeting"))
          .to eq("hi" => "DE:Hello")
        expect(File).to exist(File.join(root, "hook-ran"))
      end
    end

    it "lists the keys that failed in the locales finished before a permanent error" do
      require "ruby_llm"
      config = { "target_locales" => %w[de fr], "after_translate" => [] }
      with_app(config:, locales:) do |root|
        stub_llm_chat do |payload:, **|
          raise RubyLLM::PaymentRequiredError, "credit balance is too low" if payload.key?("greeting.hi")

          {}
        end

        out, err, code = run_cli(root, %w[translate])

        expect(out).to include("⚠️ Translation stopped: 1 key failed", "  - de: greeting.bye")
        expect(err).to include("credit balance is too low")
        expect(code).to eq(1)
      end
    end

    it "lists the keys that failed in the locale a permanent error stopped, with their reason" do
      require "ruby_llm"
      locales["de"]["greeting"].clear
      config = { "target_locales" => %w[de], "after_translate" => [], "translate" => { "batch_size" => 1 },
                 "glossary" => { "hello" => { "targets" => { "de" => "Hallo" } } } }
      with_app(config:, locales:) do |root|
        stub_llm_chat do |payload:, **|
          raise RubyLLM::PaymentRequiredError, "credit balance is too low" if payload.key?("greeting.bye")

          payload.transform_values { "Servus" }
        end

        out, _err, code = run_cli(root, %w[translate])

        expect(out).to include("⚠️ Translation stopped: 1 key failed", "  - de: greeting.hi (glossary: hello)")
        expect(code).to eq(1)
      end
    end

    it "exits 1 on a permanent error under --dry-run, running no hooks and writing nothing" do
      require "ruby_llm"
      with_app(config: { "target_locales" => %w[de], "after_translate" => ["touch hook-ran"] }, locales:) do |root|
        stub_llm_chat { |**| raise RubyLLM::UnauthorizedError, "invalid key" }

        _out, err, code = run_cli(root, %w[translate --dry-run])

        expect(err).to include("invalid key")
        expect(code).to eq(1)
        expect(File).not_to exist(File.join(root, "hook-ran"))
        expect(Dir.glob(File.join(root, ".i18n-state", "*.json"))).to be_empty
      end
    end

    it "does not hide an error that is not a provider's" do
      with_app(config: { "target_locales" => %w[de] }, locales:) do |root|
        buggy = Class.new(Locallingo::Manager) { def translate!(**) = raise(NoMethodError, "a bug") }
        stub_const("Locallingo::Manager", buggy)

        expect { run_cli(root, %w[translate]) }.to raise_error(NoMethodError, "a bug")
      end
    end

    it "reports failures but exits 0 on --dry-run" do
      with_app(config: { "target_locales" => %w[de] }, locales:) do |root|
        stub_llm_chat { |**| raise JSON::ParserError, "unexpected token" }

        out, _err, code = run_cli(root, %w[translate --dry-run])

        expect(out).to include("1 key failed")
        expect(code).to eq(0)
      end
    end
  end

  describe "translate and drifted state" do
    let(:full) { { "en" => { "greeting" => { "hi" => "Hello" } }, "de" => { "greeting" => { "hi" => "Hallo" } } } }
    let(:config) { { "target_locales" => %w[de], "after_translate" => [], "validators" => { "manual_edits" => true } } }

    def seed(root)
      write_state(root, "greeting.de.json", "greeting.old" => { "source_hash" => "1", "manual" => true })
    end

    it "names each recorded and pruned entry, marking the manual ones" do
      with_app(config:, locales: full) do |root|
        seed(root)
        stub_llm_missing_credentials

        out, _err, code = run_cli(root, %w[translate])

        expect(out).to include("  - de: greeting.hi\n", "Recorded 1 untracked translation\n", "accept-edits --key KEY",
                               "  - de: greeting.old (manual)\n", "Pruned 1 state entry\n", "Translation complete!")
        expect(code).to eq(0)

        out, = run_cli(root, %w[translate])
        expect(out).not_to include("Recorded", "Pruned", "greeting.")
      end
    end

    it "--dry-run says what it would do" do
      with_app(config:, locales: full) do |root|
        seed(root)

        out, = run_cli(root, %w[translate --dry-run])

        expect(out).to include("Would record 1 untracked translation", "Would prune 1 state entry")
        expect(read_state(root, "greeting.de.json").keys).to eq(["greeting.old"])
      end
    end
  end

  describe "validate --strict with state_drift enabled" do
    let(:full) { { "en" => { "greeting" => { "hi" => "Hello" } }, "de" => { "greeting" => { "hi" => "Hallo" } } } }

    it "fails on drift and source-locale files, and passes once translate and normalize have run" do
      config = { "target_locales" => %w[de], "after_translate" => [], "validators" => { "state_drift" => true } }
      with_app(config:, locales: full) do |root|
        write_state(root, "greeting.en.json", "greeting.hi" => { "source_hash" => "1" })

        out, _err, code = run_cli(root, %w[validate --strict])
        expect(out).to include("State drift (2)", "lingo translate --locale de", "lingo normalize")
        expect(code).to eq(1)

        run_cli(root, %w[translate])
        out, = run_cli(root, %w[normalize])
        expect(out).to include("  - greeting.en.json", "Removed 1 source-locale state file")

        expect(run_cli(root, %w[validate --strict]).last).to eq(0)
      end
    end
  end

  describe "validate" do
    it "reports missing keys and exits 1 under --strict" do
      with_app(config: { "target_locales" => %w[de] }, locales:) do |root|
        out, _err, code = run_cli(root, %w[validate --strict])
        expect(out).to include("Translation Issues Found")
        expect(out).to include("greeting.bye")
        expect(code).to eq(1)
      end
    end

    it "exits 0 when there are no violations" do
      full = { "en" => { "greeting" => { "hi" => "Hello" } }, "de" => { "greeting" => { "hi" => "Hallo" } } }
      with_app(config: { "target_locales" => %w[de] }, locales: full) do |root|
        # Sync state so nothing reads as outdated.
        Locallingo::Manager.new(config: config_for(root)).sync_state!
        out, _err, code = run_cli(root, %w[validate --strict])
        expect(out).to include("All translations valid")
        expect(code).to eq(0)
      end
    end
  end

  describe "validate --strict and state file format" do
    let(:full) { { "en" => { "greeting" => { "hi" => "Hello" } }, "de" => { "greeting" => { "hi" => "Hallo" } } } }

    it "fails on a non-canonical state file and passes once normalize has run" do
      with_app(config: { "target_locales" => %w[de] }, locales: full) do |root|
        Locallingo::Manager.new(config: config_for(root)).sync_state!
        file = File.join(root, ".i18n-state", "greeting.de.json")
        File.write(file, JSON.generate(JSON.parse(File.read(file))))

        out, _err, code = run_cli(root, %w[validate --strict])
        expect(out).to include("greeting.de.json", "lingo normalize")
        expect(code).to eq(1)

        run_cli(root, %w[normalize])
        out, _err, code = run_cli(root, %w[validate --strict])
        expect(out).to include("All translations valid")
        expect(code).to eq(0)
      end
    end
  end

  describe "normalize" do
    let(:full) { { "en" => { "greeting" => { "hi" => "Hello" } }, "de" => { "greeting" => { "hi" => "Hallo" } } } }

    def seed(root)
      write_state(root, "greeting.de.json", "greeting.z" => { "source_hash" => "2" },
                                            "greeting.hi" => { "source_hash" => "1", "manual" => true })
    end

    it "--dry-run lists the files it would rewrite and changes nothing" do
      with_app(config: { "target_locales" => %w[de] }, locales: full) do |root|
        seed(root)
        raw = File.read(File.join(root, ".i18n-state", "greeting.de.json"))

        out, _err, code = run_cli(root, %w[normalize --dry-run])

        expect(out).to include("Would normalize 1 state file", "- de: greeting.de.json", "(dry run - no changes made)")
        expect(File.read(File.join(root, ".i18n-state", "greeting.de.json"))).to eq(raw)
        expect(code).to eq(0)
      end
    end

    it "rewrites the files and reports them, then reports nothing to do" do
      with_app(config: { "target_locales" => %w[de] }, locales: full) do |root|
        seed(root)

        out, = run_cli(root, %w[normalize])
        expect(out).to include("Normalized 1 state file", "- de: greeting.de.json")
        expect(read_state(root, "greeting.de.json").keys).to eq(%w[greeting.hi greeting.z])
        expect(read_state(root, "greeting.de.json").dig("greeting.hi", "manual")).to be(true)

        out, = run_cli(root, %w[normalize])
        expect(out).to include("already canonical")
      end
    end
  end

  describe "sync" do
    let(:full) { { "en" => { "greeting" => { "hi" => "Hello" } }, "de" => { "greeting" => { "hi" => "Hallo" } } } }

    def seed(root)
      write_state(root, "greeting.de.json", "greeting.gone" => { "source_hash" => "1" },
                                            "greeting.hi" => { "source_hash" => "2" })
    end

    it "names every pruned entry and ends with the count" do
      with_app(config: { "target_locales" => %w[de] }, locales: full) do |root|
        seed(root)

        out, = run_cli(root, %w[sync])

        expect(out).to include("  - de: greeting.gone")
        expect(out.lines.last.strip).to eq("Pruned 1 state entry")
        expect(read_state(root, "greeting.de.json").keys).to eq(["greeting.hi"])
      end
    end

    it "names the outdated translations it marks current and the source-locale files it removes" do
      with_app(config: { "target_locales" => %w[de] }, locales: full) do |root|
        seed(root)
        write_state(root, "greeting.en.json", "greeting.hi" => { "source_hash" => "1" })

        out, = run_cli(root, %w[sync --dry-run])
        expect(out).to include("  - de: greeting.hi\nWould mark 1 outdated translation current",
                               "  - greeting.en.json\nWould remove 1 source-locale state file")

        out, = run_cli(root, %w[sync --locale de])
        expect(out).to include("  - de: greeting.hi\nMarked 1 outdated translation current")
        expect(out).not_to include("greeting.en.json")
      end
    end

    it "names them on --dry-run too, without writing" do
      with_app(config: { "target_locales" => %w[de] }, locales: full) do |root|
        seed(root)

        out, = run_cli(root, %w[sync --dry-run])

        expect(out).to include("  - de: greeting.gone", "(dry run - no changes made)")
        expect(out.lines.last.strip).to eq("Would prune 1 state entry")
        expect(read_state(root, "greeting.de.json").keys).to eq(%w[greeting.gone greeting.hi])
      end
    end
  end

  describe "quality" do
    let(:quality_locales) do
      { "en" => { "yoga" => { "a" => "Click here to breathe", "b" => "Stretch and stuff", "d" => "Sorry, oops" },
                  "ui" => { "c" => "Click here to continue" } } }
    end

    it "scopes the check to --prefix" do
      with_app(locales: quality_locales) do |root|
        out, _err, code = run_cli(root, %w[quality --prefix yoga. --json])

        keys = JSON.parse(out).map { |s| s["key"] }
        expect(keys).to include("yoga.a")
        expect(keys).not_to include("ui.c")
        expect(code).to eq(0)
      end
    end

    it "--ai prints a permanent provider error once and exits 1" do
      require "ruby_llm"
      with_app(locales:) do |root|
        stub_llm_chat { |**| raise RubyLLM::ForbiddenError, "no access to the model" }

        _out, err, code = run_cli(root, %w[quality --ai])

        expect(err.scan("no access to the model").size).to eq(1)
        expect(code).to eq(1)
      end
    end

    describe "--ai with keys it could not review" do
      before do
        require "ruby_llm"
        stub_const("Locallingo::RequestRetry::BASE_SLEEP_DURATION", 0)
        stub_llm_chat { |**| raise RubyLLM::OverloadedError, "overloaded" }
      end

      let(:notice) { "⚠️ The AI pass did not review 2 keys (RubyLLM::OverloadedError: 2)" }

      it "says how many and why, never that nothing was found, and exits 0" do
        with_app(locales:) do |root|
          out, _err, code = run_cli(root, %w[quality --ai])

          expect(out).to include(notice)
          expect(out).not_to include("✅")
          expect(code).to eq(0)
        end
      end

      it "says it after the static findings too" do
        with_app(locales: { "en" => { "ui" => { "a" => "Click here", "b" => "Bye" } } }) do |root|
          out, = run_cli(root, %w[quality --ai])

          expect(out).to include("Summary: 1 issues found", notice)
        end
      end

      it "says it on stderr with --json, whose stdout stays the suggestions" do
        with_app(locales:) do |root|
          out, err, = run_cli(root, %w[quality --ai --json])

          expect(JSON.parse(out)).to eq([])
          expect(err).to include(notice)
        end
      end
    end

    it "prints an AI suggestion" do
      stub_llm_chat { |**| { "greeting.hi" => { "suggestion" => "Welcome", "severity" => "High" } } }
      with_app(locales:) do |root|
        out, = run_cli(root, %w[quality --ai])

        expect(out).to include("greeting.hi", "Suggestion: Welcome")
        expect(out).not_to include("Issue:")
      end
    end

    it "checks only the keys named by repeated --key" do
      with_app(locales: quality_locales) do |root|
        out, _err, code = run_cli(root, %w[quality --key ui.c --key yoga.b --json])

        expect(JSON.parse(out).map { |s| s["key"] }.uniq).to contain_exactly("ui.c", "yoga.b")
        expect(code).to eq(0)
      end
    end

    it "fails naming the keys --key could not find" do
      with_app(locales: quality_locales) do |root|
        _out, err, code = run_cli(root, %w[quality --key ui.c --key ui.missing])

        expect(err).to include("ui.missing")
        expect(code).to eq(1)
      end
    end

    it "rejects --key combined with --prefix" do
      with_app(locales: quality_locales) do |root|
        _out, err, code = run_cli(root, %w[quality --key ui.c --prefix yoga.])

        expect(err).to include("--key and --prefix")
        expect(code).to eq(1)
      end
    end
  end

  describe "legacy flag aliases" do
    it "accepts --validate, warns deprecation, and behaves like `validate`" do
      with_app(config: { "target_locales" => %w[de] }, locales:) do |root|
        out, err, code = run_cli(root, %w[--validate --strict])
        expect(err).to match(/\[deprecated\].*--validate.*use `lingo validate`/)
        expect(out).to include("greeting.bye")
        expect(code).to eq(1)
      end
    end
  end

  describe "status (default command)" do
    it "prints status when no command is given" do
      with_app(config: { "target_locales" => %w[de] }, locales:) do |root|
        out, _err, _code = run_cli(root, [])
        expect(out).to include("Translation Status")
        expect(out).to include("Missing: 1")
      end
    end
  end

  describe "hash" do
    it "prints the source hash as json with --json" do
      with_app(config: { "target_locales" => %w[de] }, locales:) do |root|
        out, _err, _code = run_cli(root, %w[hash --json])
        expect(out).to include('"hash":')
      end
    end
  end

  describe "accept-edits" do
    let(:accept_config) do
      { "target_locales" => %w[de], "validators" => { "manual_edits" => true } }
    end
    let(:accept_locales) do
      {
        "en" => { "g" => { "hi" => "Hello", "bye" => "Goodbye" } },
        "de" => { "g" => { "hi" => "Hallo edited", "bye" => "Tschau" } }
      }
    end

    def seed_state(root)
      write_state(root, "g.de.json",
                  "g.hi" => { "source_hash" => Locallingo::StateStore.hash("Hello"),
                              "target_hash" => "00000000" },
                  "g.bye" => { "source_hash" => Locallingo::StateStore.hash("Goodbye"),
                               "target_hash" => Locallingo::StateStore.hash("Tschau") })
    end

    it "unscoped accepts only drifted keys" do
      with_app(config: accept_config, locales: accept_locales) do |root|
        seed_state(root)

        out, _err, _code = run_cli(root, %w[accept-edits])

        state = read_state(root, "g.de.json")
        expect(state.dig("g.hi", "manual")).to be(true)
        expect(state.fetch("g.bye")).not_to have_key("manual")
        expect(out).to include("1")
      end
    end

    it "--key stamps only the named key" do
      with_app(config: accept_config, locales: accept_locales) do |root|
        seed_state(root)

        run_cli(root, %w[accept-edits --locale de --key g.bye])

        state = read_state(root, "g.de.json")
        expect(state.dig("g.bye", "manual")).to be(true)
        expect(state.fetch("g.hi")).not_to have_key("manual")
      end
    end

    it "--all stamps every translated key" do
      with_app(config: accept_config, locales: accept_locales) do |root|
        seed_state(root)

        run_cli(root, %w[accept-edits --all])

        state = read_state(root, "g.de.json")
        expect(state.dig("g.hi", "manual")).to be(true)
        expect(state.dig("g.bye", "manual")).to be(true)
      end
    end

    it "fails loudly for an unknown --key" do
      with_app(config: accept_config, locales: accept_locales) do |root|
        seed_state(root)

        _out, err, code = run_cli(root, %w[accept-edits --key g.nope])

        expect(err).to include("g.nope")
        expect(code).to eq(1)
      end
    end
  end

  describe ".locallingo.rb setup file" do
    it "loads it before dispatch so it can configure credentials" do
      with_app(config: { "target_locales" => %w[de] }, locales:) do |root|
        File.write(
          File.join(root, ".locallingo.rb"),
          'Locallingo.configure { |c| c.anthropic_api_key = "from-setup" }'
        )

        _out, _err, code = run_cli(root, %w[status])

        expect(code).to eq(0)
        expect(Locallingo.settings.anthropic_api_key).to eq("from-setup")
      end
    end

    it "runs silently without one" do
      with_app(config: { "target_locales" => %w[de] }, locales:) do |root|
        _out, err, code = run_cli(root, %w[status])
        expect(code).to eq(0)
        expect(err).to be_empty
      end
    end

    it "propagates errors from the setup file instead of swallowing them" do
      with_app(config: { "target_locales" => %w[de] }, locales:) do |root|
        File.write(File.join(root, ".locallingo.rb"), "NoSuchConstant.boom!")

        expect { run_cli(root, %w[status]) }.to raise_error(NameError, /NoSuchConstant/)
      end
    end
  end
end
