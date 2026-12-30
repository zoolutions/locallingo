# frozen_string_literal: true

require "spec_helper"

# #translate! when a source key changed its shape (a text became a block, a
# list, ...): the target gets the source's shape and the state follows.
RSpec.describe Locallingo::Manager do
  let(:config) do
    { "validators" => { "state_drift" => true, "manual_edits" => true }, "translate" => { "pause" => 0 } }
  end

  def hash(text) = Locallingo::StateStore.hash(text)
  def tracked(source, target) = { "source_hash" => hash(source), "target_hash" => hash(target) }
  def manager(root, **) = described_class.new(config: config_for(root), **)
  def locale_path(root, name) = File.join(root, "config", "locales", name)
  def read_locale(root, name) = YAML.load_file(locale_path(root, name))
  def write_locale(root, name, content) = File.write(locale_path(root, name), content)
  def locale_names(root, locale) = Dir.glob("*#{locale}.yml", base: locale_path(root, "")).sort

  # Answers every requested key with its source text in capitals.
  def stub_upcase(except: [])
    stub_llm_chat { |payload:, **| payload.except(*except).transform_values(&:upcase) }
  end

  def app(source, target, &)
    with_app(config:, locales: { "en" => { "widgets" => source }, "de" => { "widgets" => target } }, &)
  end

  {
    "text to block" => [{ "empty" => { "title" => "Nothing", "text" => "Add one" } }, { "empty" => "Nichts" },
                        %w[widgets.empty]],
    "block to text" => [{ "empty" => "Nothing" }, { "empty" => { "title" => "Nichts", "text" => "Neu" } },
                        %w[widgets.empty.text widgets.empty.title]],
    "text to list" => [{ "empty" => %w[One Two] }, { "empty" => "Eins" }, %w[widgets.empty]],
    "list to block" => [{ "empty" => { "title" => "Nothing" } }, { "empty" => %w[Eins Zwei] },
                        %w[widgets.empty[0] widgets.empty[1]]],
    "block to list" => [{ "empty" => ["One"] }, { "empty" => { "title" => "Nichts" } }, %w[widgets.empty.title]],
    "list item, text to block" => [{ "empty" => [{ "name" => "One" }] }, { "empty" => ["Eins"] },
                                   %w[widgets.empty[0]]]
  }.each do |change, (source, target, replaced)|
    it "gives the target the source's shape and prunes what it replaced: #{change}" do
      app(source.merge("add" => "Add"), target.merge("add" => "Neu")) do |root|
        write_state(root, "widgets.de.json", replaced.to_h { |key| [key, tracked("a", "b")] }
                                                     .merge("widgets.add" => tracked("Add", "Neu")))
        stub_upcase
        mgr = manager(root)

        expect(mgr.translate!).to eq("de" => [])

        widgets = read_locale(root, "widgets.de.yml").dig("de", "widgets")
        expect(widgets.fetch("add")).to eq("Neu")
        flat = Locallingo::KeyFlattener.flatten(source)
        expect(Locallingo::KeyFlattener.flatten(widgets.except("add"))).to eq(flat.transform_values(&:upcase))
        expect(read_state(root, "widgets.de.json").keys)
          .to contain_exactly("widgets.add", *flat.keys.map { |key| "widgets.#{key}" })
        expect(mgr.state_changes.fetch("de")).to have_attributes(pruned: replaced, pruned_manual: [], recorded: [])
        expect(manager(root).validate).to eq([])
      end
    end
  end

  describe "the replaced entries" do
    let(:source) { { "empty" => { "title" => "Nothing" }, "add" => "Add" } }
    let(:target) { { "empty" => "Nichts", "add" => "Neu" } }

    before { stub_upcase }

    it "are named as manual when they were, next to the ones that were already dead" do
      app(source, target) do |root|
        write_state(root, "widgets.de.json", "widgets.empty" => tracked("a", "b").merge("manual" => true),
                                             "widgets.add" => tracked("Add", "Neu"),
                                             "widgets.gone" => tracked("a", "b"))
        mgr = manager(root)
        mgr.translate!

        expect(mgr.state_changes.fetch("de"))
          .to have_attributes(pruned: %w[widgets.empty widgets.gone], pruned_manual: %w[widgets.empty])
        expect(read_state(root, "widgets.de.json").keys).to eq(%w[widgets.add widgets.empty.title])
      end
    end

    it "are pruned with force_keys, which prunes nothing else" do
      app(source, target) do |root|
        write_state(root, "widgets.de.json", "widgets.empty" => tracked("a", "b"), "widgets.gone" => tracked("a", "b"))
        mgr = manager(root)
        mgr.translate!(force_keys: ["widgets.empty.title"])

        expect(read_state(root, "widgets.de.json").keys).to eq(%w[widgets.empty.title widgets.gone])
        expect(mgr.state_changes.fetch("de")).to have_attributes(pruned: %w[widgets.empty], recorded: [])
      end
    end

    it "are only named on a dry run" do
      app(source, target) do |root|
        write_state(root, "widgets.de.json", "widgets.empty" => tracked("a", "b"),
                                             "widgets.add" => tracked("Add", "Neu"))
        files = Dir.glob(File.join(root, "{config,.i18n-state}", "**", "*.{yml,json}")).to_h { |f| [f, File.read(f)] }
        mgr = manager(root, dry_run: true)
        mgr.translate!

        expect(mgr.state_changes.fetch("de")).to have_attributes(pruned: %w[widgets.empty])
        expect(files).to eq(files.to_h { |file, _| [file, File.read(file)] })
      end
    end
  end

  it "keeps the old value and its entry while no key of the new shape could be translated" do
    app({ "empty" => { "title" => "Nothing" } }, { "empty" => "Nichts" }) do |root|
      write_state(root, "widgets.de.json", "widgets.empty" => tracked("a", "Nichts"))
      stub_const("Locallingo::BatchTranslator::BASE_SLEEP_DURATION", 0)
      stub_upcase(except: ["widgets.empty.title"])

      expect(manager(root).translate!).to eq("de" => ["widgets.empty.title"])

      expect(read_locale(root, "widgets.de.yml")).to eq("de" => { "widgets" => { "empty" => "Nichts" } })
      expect(read_state(root, "widgets.de.json").keys).to eq(["widgets.empty"])
    end
  end

  describe "the file it writes" do
    before { stub_upcase }

    it "is the namespace's own for a list at the top level" do
      with_app(config:, locales: { "en" => { "steps" => %w[One Two] }, "de" => { "steps" => "Eins" } }) do |root|
        manager(root).translate!

        expect(locale_names(root, "de")).to eq(["steps.de.yml"])
        expect(read_locale(root, "steps.de.yml")).to eq("de" => { "steps" => %w[ONE TWO] })
      end
    end

    it "is the one that holds the value of the old shape" do
      app({ "empty" => { "title" => "Nothing", "text" => "Add" } }, { "add" => "Neu" }) do |root|
        write_locale(root, "de.yml", { "de" => { "widgets" => { "empty" => "Nichts" }, "other" => "x" } }.to_yaml)

        manager(root).translate!

        expect(read_locale(root, "de.yml"))
          .to eq("de" => { "widgets" => { "empty" => { "title" => "NOTHING", "text" => "ADD" } }, "other" => "x" })
        expect(read_locale(root, "widgets.de.yml")).to eq("de" => { "widgets" => { "add" => "Neu" } })
      end
    end

    it "is the one that holds an outdated translation, so the new one is the one that is read" do
      app({ "add" => "Add one" }, { "new" => "Neu" }) do |root|
        write_locale(root, "de.yml", { "de" => { "widgets" => { "add" => "Hinzu" } } }.to_yaml)
        write_state(root, "widgets.de.json", "widgets.add" => tracked("Add", "Hinzu"))

        manager(root).translate!

        expect(read_locale(root, "de.yml")).to eq("de" => { "widgets" => { "add" => "ADD ONE" } })
        expect(manager(root).validate).to eq([])
      end
    end

    it "is not reached with a file of the locale it cannot read: that raises before any request" do
      app({ "add" => "Add" }, {}) do |root|
        write_locale(root, "other.de.yml", "de: [")
        requests = 0
        stub_llm_chat { |payload:, **| payload.tap { requests += 1 } }

        expect { manager(root).translate!(force_keys: ["widgets.add"]) }.to raise_error(Psych::SyntaxError)
        expect(requests).to eq(0)
      end
    end

    ["", "# nothing yet\n", "--- []\n", "de:\n", "de: []\n"].each do |content|
      it "may hold no translations yet: #{content.inspect}" do
        app({ "add" => "Add" }, {}) do |root|
          write_locale(root, "widgets.de.yml", content)

          manager(root).translate!

          expect(read_locale(root, "widgets.de.yml")).to eq("de" => { "widgets" => { "add" => "ADD" } })
        end
      end
    end
  end
end
