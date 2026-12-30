# frozen_string_literal: true

require "spec_helper"

RSpec.describe Locallingo::QualityChecker do
  def checker_for(root, **kwargs)
    described_class.new(config: config_for(root), **kwargs)
  end

  describe "#check static rules" do
    it "flags 'click here' and vague words" do
      with_app(locales: { "en" => { "ui" => { "link" => "Click here to continue",
                                              "note" => "and other stuff" } } }) do |root|
        suggestions = checker_for(root).check(locale: "en")
        issues = suggestions.map { |s| s[:issue] }
        expect(issues).to include(a_string_matching(/click here/i))
        expect(issues).to include(a_string_matching(/stuff/i))
      end
    end

    it "reports a universal fix for 'can not' with a case-preserving fix payload" do
      with_app(locales: { "en" => { "ui" => { "msg" => "You can not do that" } } }) do |root|
        suggestions = checker_for(root).check(locale: "en")
        fix = suggestions.find { |s| s[:fix] }
        expect(fix[:fix]).to eq(from: "can not", to: "cannot")
      end
    end
  end

  describe "British spellings" do
    it "is off by default" do
      with_app(locales: { "en" => { "ui" => { "t" => "Organization center" } } }) do |root|
        suggestions = checker_for(root).check(locale: "en")
        expect(suggestions.select { |s| s[:category] == :british_spelling }).to be_empty
      end
    end

    it "flags American spellings when enabled, source locale only" do
      with_app(
        config: { "quality" => { "british_spellings" => true } },
        locales: { "en" => { "ui" => { "t" => "Organization center" } } }
      ) do |root|
        suggestions = checker_for(root).check(locale: "en")
        matches = suggestions.select { |s| s[:category] == :british_spelling }.map { |s| s[:match] }
        expect(matches).to include("organization", "center")
      end
    end
  end

  describe "terminology" do
    it "uses the banking list when configured, flagging 'wire transfer'" do
      with_app(
        config: { "quality" => { "terminology" => "banking" } },
        locales: { "en" => { "ui" => { "t" => "Send a wire transfer" } } }
      ) do |root|
        issues = checker_for(root).check(locale: "en").filter_map { |s| s[:issue] }
        expect(issues).to include(a_string_matching(/bank transfer/i))
      end
    end
  end

  describe "#fix!" do
    it "rewrites fixable suggestions in the locale file, preserving case" do
      with_app(locales: { "en" => { "ui" => { "a" => "You can not go", "b" => "Can not stop" } } }) do |root|
        result = checker_for(root).fix!(locale: "en")
        expect(result[:fixed]).to eq(1)

        content = File.read(File.join(root, "config/locales/ui.en.yml"))
        expect(content).to include("You cannot go")
        expect(content).to include("Cannot stop")
      end
    end

    it "applies every fix of one text, also in a file named after the locale alone" do
      config = { "quality" => { "british_spellings" => true } }
      with_app(config:, locales: { "en" => { "ui" => { "b" => "color" } } }) do |root|
        file = File.join(root, "config/locales/en.yml")
        File.write(file, { "en" => { "a" => "You can not pick a color" } }.to_yaml)

        expect(checker_for(root).fix!(locale: "en")).to eq(fixed: 2, skipped: 1)
        expect(YAML.load_file(file)).to eq("en" => { "a" => "You cannot pick a colour" })
      end
    end

    it "counts and names a fixable suggestion whose text is folded in the file" do
      text = "You can not #{"go there " * 12}today"
      with_app(locales: { "en" => { "ui" => { "a" => text } } }) do |root|
        result = nil
        expect { result = checker_for(root).fix!(locale: "en") }.to output(/Not fixed: ui\.a/).to_stderr
        expect(result[:fixed]).to eq(0)
        expect(result[:skipped]).to eq(checker_for(root).check(locale: "en").size)
      end
    end

    it "does not write when dry_run is true" do
      with_app(locales: { "en" => { "ui" => { "a" => "You can not go" } } }) do |root|
        before = File.read(File.join(root, "config/locales/ui.en.yml"))
        checker_for(root).fix!(locale: "en", dry_run: true)
        expect(File.read(File.join(root, "config/locales/ui.en.yml"))).to eq(before)
      end
    end
  end

  describe "AI suggestions" do
    it "returns [] and warns when credentials are missing" do
      with_app(locales: { "en" => { "ui" => { "a" => "Hi" } } }) do |root|
        stub_llm_missing_credentials
        checker = checker_for(root)
        expect(checker.suggest_improvements({ "ui.a" => "Hi" }, "en")).to eq([])
      end
    end

    it "maps provider output into suggestion hashes when credentials present" do
      with_app(locales: { "en" => { "ui" => { "a" => "Hi" } } }) do |root|
        stub_llm_chat do |**|
          { "ui.a" => { "issue" => "too terse", "suggestion" => "Hello", "severity" => "warning" } }
        end
        result = checker_for(root).suggest_improvements({ "ui.a" => "Hi" }, "en")
        expect(result.first).to include(key: "ui.a", source: :ai, severity: :warning, issue: "too terse")
      end
    end

    it "includes the locale's language guide in the AI review prompt" do
      with_app(
        config: { "language_guides" => { "de" => "Use du-form for yoga.*, Sie-form elsewhere." } },
        locales: { "de" => { "yoga" => { "a" => "Atme ein" } } }
      ) do |root|
        prompts = []
        stub_llm_chat do |instructions:, **|
          prompts << instructions
          {}
        end
        checker_for(root).check(locale: "de", use_ai: true)
        expect(prompts.first).to include("Use du-form for yoga.*, Sie-form elsewhere.")
      end
    end

    it "omits other locales' language guides from the AI review prompt" do
      with_app(
        config: { "language_guides" => { "sv" => "Swedish-only rule" } },
        locales: { "de" => { "yoga" => { "a" => "Atme ein" } } }
      ) do |root|
        prompts = []
        stub_llm_chat do |instructions:, **|
          prompts << instructions
          {}
        end
        checker_for(root).check(locale: "de", use_ai: true)
        expect(prompts.first).not_to include("Swedish-only rule")
      end
    end

    it "samples at most quality.sample_size keys" do
      keys = (1..5).to_h { |i| ["k#{i}", "Text #{i}"] }
      with_app(config: { "quality" => { "sample_size" => 2 } }, locales: { "en" => { "ui" => keys } }) do |root|
        payloads = []
        stub_llm_chat do |payload:, **|
          payloads << payload
          {}
        end
        checker_for(root).check(locale: "en", use_ai: true)
        expect(payloads.first.size).to eq(2)
      end
    end
  end

  describe "#check with keys:" do
    it "sends every named key to the AI pass, unsampled" do
      keys = (1..5).to_h { |i| ["k#{i}", "Text #{i}"] }
      with_app(config: { "quality" => { "sample_size" => 1 } }, locales: { "en" => { "ui" => keys } }) do |root|
        payloads = []
        stub_llm_chat do |payload:, **|
          payloads << payload
          {}
        end
        checker_for(root).check(locale: "en", use_ai: true, keys: %w[ui.k1 ui.k3 ui.k5])
        expect(payloads.first.keys).to eq(%w[ui.k1 ui.k3 ui.k5])
      end
    end
  end

  describe "#check with prefix:" do
    let(:locales) do
      { "en" => { "yoga" => { "a" => "Click here to breathe", "b" => "Stretch" },
                  "ui" => { "c" => "Click here to continue" } } }
    end

    it "scopes the static checks to keys under the prefix" do
      with_app(locales:) do |root|
        keys = checker_for(root).check(locale: "en", prefix: "yoga.").map { |s| s[:key] }
        expect(keys).to include("yoga.a")
        expect(keys).not_to include("ui.c")
      end
    end

    it "sends only keys under the prefix to the AI pass" do
      with_app(locales:) do |root|
        payloads = []
        stub_llm_chat do |payload:, **|
          payloads << payload
          {}
        end
        checker_for(root).check(locale: "en", use_ai: true, prefix: "yoga.")
        expect(payloads.first.keys).to contain_exactly("yoga.a", "yoga.b")
      end
    end

    it "raises when no key matches the prefix" do
      with_app(locales:) do |root|
        expect { checker_for(root).check(locale: "en", prefix: "nope.") }
          .to raise_error(Locallingo::Error, /No keys match prefix "nope\." in en/)
      end
    end
  end

  describe "#check_texts" do
    def bare_checker(**kwargs)
      Dir.mktmpdir do |root|
        yield described_class.new(config: Locallingo::Configuration.load(root_path: root), **kwargs), root
      end
    end

    it "raises on a key given both as a Symbol and as a String" do
      bare_checker do |checker|
        expect { checker.check_texts({ a: "x", "a" => "y" }, locale: "en") }
          .to raise_error(Locallingo::Error, /Duplicate key "a"/)
      end
    end

    it "returns the static findings for a hash without reading any locale file" do
      bare_checker do |checker, root|
        expect(Dir.exist?(File.join(root, "config/locales"))).to be(false)
        allow(YAML).to receive(:load_file).and_call_original

        suggestions = checker.check_texts({ "a" => "Click here to continue", b: "You can not do that" }, locale: "en")

        expect(suggestions.map { |s| s[:key] }).to include("a", "b")
        expect(suggestions.find { |s| s[:fix] }).to include(key: "b", fix: { from: "can not", to: "cannot" })
        expect(suggestions.map { |s| s[:source] }.uniq).to eq([:static])
        expect(YAML).not_to have_received(:load_file)
      end
    end

    it "sends every given key to the AI pass, unsampled" do
      payloads = []
      stub_llm_chat do |payload:, **|
        payloads << payload
        { "k2" => { "issue" => "stiff", "suggestion" => "Hallo", "severity" => "warning" } }
      end
      texts = (1..5).to_h { |i| ["k#{i}", "Text #{i}"] }

      bare_checker do |checker|
        allow(checker.config).to receive(:quality_sample_size).and_return(1)
        suggestions = checker.check_texts(texts, locale: "de", use_ai: true)

        expect(payloads).to eq([texts])
        expect(suggestions.last).to include(key: "k2", source: :ai, severity: :warning, locale: "de")
      end
    end

    it "makes no AI call for an empty hash" do
      payloads = []
      stub_llm_chat do |payload:, **|
        payloads << payload
        {}
      end

      bare_checker { |checker| expect(checker.check_texts({}, locale: "en", use_ai: true)).to eq([]) }
      expect(payloads).to be_empty
    end

    it "raises a permanent provider error, from #check and #check_key too" do
      require "ruby_llm"
      calls = 0
      error = RubyLLM::PaymentRequiredError.new("credit balance is too low")
      stub_llm_chat do |**|
        calls += 1
        raise error
      end

      with_app(locales: { "en" => { "ui" => { "msg" => "Hello" } } }) do |root|
        checker = checker_for(root)

        expect { checker.check_texts({ "a" => "Hello" }, locale: "en", use_ai: true) }.to raise_error(error)
        expect { checker.check(locale: "en", use_ai: true) }.to raise_error(error)
        expect { checker.check_key("ui.msg", "en", use_ai: true) }.to raise_error(error)
      end
      expect(calls).to eq(3)
    end

    it "still returns the static findings, with a warning, after a transient provider error" do
      require "ruby_llm"
      stub_const("Locallingo::RequestRetry::BASE_SLEEP_DURATION", 0)
      stub_llm_chat { |**| raise RubyLLM::ServerError, "boom" }

      bare_checker do |checker|
        suggestions = nil
        expect { suggestions = checker.check_texts({ "a" => "You can not do that" }, locale: "en", use_ai: true) }
          .to output(/AI suggestion failed: boom/).to_stderr
        expect(suggestions.map { |s| s[:source] }.uniq).to eq([:static])
      end
    end

    it "is what #check and #check_key return for the same texts" do
      locales = { "en" => { "ui" => { "link" => "Click here to continue", "msg" => "You can not do that" } } }
      with_app(locales:) do |root|
        checker = checker_for(root)
        texts = { "ui.link" => "Click here to continue", "ui.msg" => "You can not do that" }

        expect(checker.check(locale: "en")).to eq(checker.check_texts(texts, locale: "en"))
        expect(checker.check_key("ui.msg", "en")).to eq(checker.check_texts(texts.slice("ui.msg"), locale: "en"))
        expect(checker.check_key("ui.nope", "en")).to eq([{ key: "ui.nope", error: "Key not found" }])
      end
    end
  end

  describe "#unreviewed" do
    before do
      require "ruby_llm"
      stub_const("Locallingo::RequestRetry::BASE_SLEEP_DURATION", 0)
    end

    let(:locales) { { "en" => { "ui" => { "a" => "You can not go", "b" => "Bye" } } } }
    let(:overloaded) { { "error" => "RubyLLM::OverloadedError" } }

    def with_checker
      with_app(locales:) { |root| yield checker_for(root) }
    end

    it "is empty before any call, after a complete review and after a run without the AI pass" do
      stub_llm_chat { |**| {} }
      with_checker do |checker|
        expect(checker.unreviewed).to eq({})
        checker.check_texts({ "a" => "Hi" }, locale: "en", use_ai: true)
        expect(checker.unreviewed).to eq({})
        checker.check(locale: "en")
        expect(checker.unreviewed).to eq({})
      end
    end

    it "is empty, with the findings returned, when a transient error clears within the retries" do
      calls = 0
      stub_llm_chat do |**|
        calls += 1
        raise RubyLLM::OverloadedError, "overloaded" if calls < 3

        { "a" => { "issue" => "terse", "suggestion" => "Hello", "severity" => "warning" } }
      end
      with_checker do |checker|
        found = checker.check_texts({ "a" => "Hi" }, locale: "en", use_ai: true)
        expect(found).to eq([{ key: "a", text: "Hi", locale: "en", source: :ai, issue: "terse",
                               suggestion: "Hello", severity: :warning }])
        expect(checker.unreviewed).to eq({})
      end
    end

    it "names every key sent, from all three methods, when the retries are spent" do
      stub_llm_chat { |**| raise RubyLLM::OverloadedError, "overloaded" }
      with_checker do |checker|
        found = checker.check_texts({ a: "You can not go", "b" => "Bye" }, locale: "en", use_ai: true)
        expect(found.map { |s| s[:source] }.uniq).to eq([:static])
        expect(checker.unreviewed).to eq("a" => overloaded, "b" => overloaded)

        checker.check(locale: "en", use_ai: true)
        expect(checker.unreviewed).to eq("ui.a" => overloaded, "ui.b" => overloaded)

        checker.check_key("ui.b", "en", use_ai: true)
        expect(checker.unreviewed).to eq("ui.b" => overloaded)
      end
    end

    it "is reset by the next call, also one that finds no text or raises" do
      stub_llm_chat { |**| raise RubyLLM::OverloadedError, "overloaded" }
      with_checker do |checker|
        resets = [-> { checker.check_key("ui.nope", "en", use_ai: true) },
                  -> { checker.check_texts({}, locale: "en", use_ai: true) },
                  -> { checker.check(locale: "en", prefix: "nope.") }]
        resets.each do |call|
          checker.check_texts({ "a" => "Hi" }, locale: "en", use_ai: true)
          expect(checker.unreviewed).not_to be_empty
          begin
            call.call
          rescue Locallingo::Error => e
            expect(e.message).to include("No keys match")
          end
          expect(checker.unreviewed).to eq({})
        end
      end
    end

    it "is empty after a run without the AI pass that a failing review overlapped" do
      stub_llm_missing_credentials
      with_checker do |checker|
        overlapping = true
        allow(Locallingo::Quality::StaticRules).to receive(:check).and_wrap_original do |original, *args|
          if overlapping
            overlapping = false
            checker.check_texts({ "b" => "Bye" }, locale: "en", use_ai: true)
          end
          original.call(*args)
        end

        checker.check_texts({ "a" => "Hi" }, locale: "en")
        expect(checker.unreviewed).to eq({})
      end
    end

    it "names every key when the credentials are missing, without raising" do
      stub_llm_missing_credentials
      with_checker do |checker|
        checker.check(locale: "en", use_ai: true)
        missing = { "error" => "Locallingo::MissingCredentialsError" }
        expect(checker.unreviewed).to eq("ui.a" => missing, "ui.b" => missing)
      end
    end

    it "names every key when a permanent error is raised" do
      stub_llm_chat { |**| raise RubyLLM::PaymentRequiredError, "balance" }
      with_checker do |checker|
        expect { checker.check(locale: "en", use_ai: true) }.to raise_error(RubyLLM::PaymentRequiredError)
        expect(checker.unreviewed.keys).to contain_exactly("ui.a", "ui.b")
      end
    end

    it "names a value that is not a String, and leaves nil out" do
      payloads = []
      stub_llm_chat do |payload:, **|
        payloads << payload
        {}
      end
      with_checker do |checker|
        texts = { "a" => "Hi", "b" => { "c" => "Bye" }, "d" => nil }
        expect { checker.check_texts(texts, locale: "en", use_ai: true) }
          .to output("⚠️  AI suggestion failed: not a String: b (1 key not reviewed)\n").to_stderr
        expect(payloads).to eq([{ "a" => "Hi" }])
        expect(checker.unreviewed).to eq("b" => { "error" => "TypeError" })
      end
    end

    it "warns about a value that is not a String without the AI pass too" do
      with_checker do |checker|
        expect { checker.check_texts({ "a" => 5 }, locale: "en") }.to output(/Not checked: a is not a String/).to_stderr
        expect(checker.unreviewed).to eq({})
      end
    end

    it "names every key of a reply cut off after its first entry" do
      cut = '{"a": {"issue": "x", "suggestion": "y", "severity": "info"}, "b": {"issue": "tr'
      context = RubyLLM.context { |c| c.openai_api_key = "key" }
      conversation = double
      allow(conversation).to receive_messages(with_instructions: conversation, ask: double(content: cut))
      allow(context).to receive(:chat).and_return(conversation)
      with_app(locales:) do |root|
        checker = checker_for(root, context:)
        expect(checker.suggest_improvements({ "a" => "Hi", "b" => "Bye" }, "en")).to eq([])
        expect(checker.unreviewed.keys).to contain_exactly("a", "b")
      end
    end
  end

  it "raises a broken glossary instead of reporting a failed review" do
    stub_llm_chat { |**| {} }
    with_app(config: { "glossary" => { "x" => 1 } }, locales: { "en" => { "ui" => { "a" => "Hi" } } }) do |root|
      expect { checker_for(root).check(locale: "en", use_ai: true) }.to raise_error(Locallingo::Error)
    end
  end

  it "sends no request for a configured locale without texts, and raises for an unknown one" do
    calls = 0
    stub_llm_chat do |**|
      calls += 1
      {}
    end
    with_app(locales: { "en" => { "ui" => { "a" => "Hi" } } }) do |root|
      expect(checker_for(root).check(locale: "de", use_ai: true)).to eq([])
      expect { checker_for(root).check(locale: "dd") }.to raise_error(Locallingo::Error, /No translations found for dd/)
    end
    expect(calls).to eq(0)
  end

  describe "context:" do
    it "runs the AI pass on the given RubyLLM context" do
      require "ruby_llm"
      context = RubyLLM.context { |c| c.openai_api_key = "tenant-key" }
      conversation = double
      allow(conversation).to receive_messages(with_instructions: conversation, ask: double(content: "{}"))
      allow(context).to receive(:chat).and_return(conversation)

      Dir.mktmpdir do |root|
        checker = described_class.new(config: Locallingo::Configuration.load(root_path: root), context:)
        checker.check_texts({ "a" => "Hallo" }, locale: "de", use_ai: true)
      end

      expect(context).to have_received(:chat)
    end
  end

  describe "glossary in the AI review prompt" do
    let(:glossary) do
      { "Workspace" => "the tenant account",
        "order line" => { "meaning" => "one item on an order", "targets" => { "de" => "Bestellposition" } } }
    end

    def review_prompt(locale)
      with_app(config: { "glossary" => glossary }, locales: { locale => { "ui" => { "a" => "Text" } } }) do |root|
        prompts = []
        stub_llm_chat do |instructions:, **|
          prompts << instructions
          {}
        end
        checker_for(root).check(locale:, use_ai: true)
        return prompts.first
      end
    end

    it "keeps a String entry's line as before and renders a Hash entry's meaning and target, not its Hash" do
      prompt = review_prompt("de")

      expect(prompt).to include(%(        - "Workspace" = the tenant account\n))
      expect(prompt).to include(%(- "order line" = one item on an order (use exactly: "Bestellposition")))
      expect(prompt).not_to include("=>")
    end

    it "leaves the target out when reviewing another locale" do
      expect(review_prompt("en")).not_to include("Bestellposition")
    end
  end
end
