# frozen_string_literal: true

require "spec_helper"

# How Manager keeps the state in step with the locale files: #translate!,
# #sync_state!, #normalize_state! and the state_drift validator.
RSpec.describe Locallingo::Manager do
  let(:locales) do
    {
      "en" => { "menu" => { "open" => "Open", "close" => "Close" }, "page" => { "title" => "Title" } },
      "de" => { "menu" => { "open" => "Öffnen", "close" => "Zu" }, "page" => { "title" => "Titel" } }
    }
  end
  let(:config) { { "target_locales" => %w[de], "validators" => { "state_drift" => true, "manual_edits" => true } } }

  def hash(text) = Locallingo::StateStore.hash(text)
  def tracked(source, target) = { "source_hash" => hash(source), "target_hash" => hash(target) }
  def manager(root, **) = described_class.new(config: config_for(root), **)

  def snapshot(root) = Dir.glob(File.join(root, ".i18n-state", "*.json")).to_h { |f| [File.basename(f), File.read(f)] }

  def drift(root)
    manager(root).validate.select { |v| v[:type] == :state_drift }.map { |v| v.values_at(:locale, :key) }
  end

  # menu: one dead entry, one untracked translation. page: in step, but
  # written unsorted and compact, so any rewrite of it shows.
  def seed(root)
    write_state(root, "menu.de.json", "menu.gone" => tracked("a", "b"), "menu.open" => tracked("Open", "Öffnen"))
    File.write(File.join(root, ".i18n-state", "page.de.json"), JSON.generate("page.title" => tracked("Title", "Titel")))
  end

  describe "#translate! with nothing to translate" do
    it "prunes dead entries and records untracked translations without credentials, touching no other file" do
      with_app(config:, locales:) do |root|
        seed(root)
        stub_llm_missing_credentials
        page = snapshot(root).fetch("page.de.json")
        mgr = manager(root)

        expect(mgr.translate!).to eq("de" => [])

        expect(read_state(root, "menu.de.json"))
          .to eq("menu.close" => tracked("Close", "Zu"), "menu.open" => tracked("Open", "Öffnen"))
        expect(snapshot(root).fetch("page.de.json")).to eq(page)
        expect(mgr.state_changes.fetch("de")).to have_attributes(pruned: ["menu.gone"], recorded: ["menu.close"])
      end
    end

    it "writes no state file when the state is in step, a misplaced key included" do
      with_app(config:, locales:) do |root|
        write_state(root, "page.de.json", "page.title" => tracked("Title", "Titel"),
                                          "menu.open" => tracked("Open", "Öffnen"),
                                          "menu.close" => tracked("Close", "Zu"))
        before = snapshot(root)

        manager(root).translate!

        expect(snapshot(root)).to eq(before)
      end
    end

    it "only names the changes on a dry run" do
      with_app(config:, locales:) do |root|
        seed(root)
        before = snapshot(root)
        mgr = manager(root, dry_run: true)

        mgr.translate!

        expect(mgr.state_changes.fetch("de")).to have_attributes(pruned: ["menu.gone"], recorded: ["menu.close"])
        expect(snapshot(root)).to eq(before)
      end
    end

    it "keeps hand-edit drift and the manual flag" do
      with_app(config:, locales:) do |root|
        entries = { "menu.close" => { "source_hash" => "stale000", "target_hash" => "cafecafe", "manual" => true },
                    "menu.open" => { "source_hash" => hash("Open"), "target_hash" => "cafecafe" } }
        write_state(root, "menu.de.json", entries.merge("menu.gone" => tracked("a", "b")))

        manager(root).translate!

        expect(read_state(root, "menu.de.json")).to eq(entries)
      end
    end
  end

  describe "#translate! with keys to translate" do
    it "reconciles the rest of the locale and lists no key it translated" do
      with_app(config:, locales:) do |root|
        seed(root)
        write_state(root, "page.de.json", "page.title" => { "source_hash" => "stale000" })
        stub_llm_chat { |**| { "page.title" => "Neuer Titel" } }
        mgr = manager(root)

        expect(mgr.translate!).to eq("de" => [])

        expect(read_state(root, "page.de.json")).to eq("page.title" => tracked("Title", "Neuer Titel"))
        expect(read_state(root, "menu.de.json").keys).to eq(%w[menu.close menu.open])
        expect(mgr.state_changes.fetch("de")).to have_attributes(pruned: ["menu.gone"], recorded: ["menu.close"])
      end
    end

    it "leaves an outdated entry whose translation failed outdated" do
      with_app(config: config.merge("translate" => { "pause" => 0 }), locales:) do |root|
        seed(root)
        stale = { "source_hash" => "stale000", "target_hash" => hash("Titel") }
        write_state(root, "page.de.json", "page.title" => stale)
        stub_llm_chat { |**| {} }

        expect(manager(root).translate!).to eq("de" => ["page.title"])

        expect(read_state(root, "page.de.json")).to eq("page.title" => stale)
        expect(read_state(root, "menu.de.json").keys).to eq(%w[menu.close menu.open])
      end
    end
  end

  describe "#translate! scoped" do
    let(:config) { { "target_locales" => %w[de sv] } }

    it "reconciles only the named locale" do
      with_app(config:, locales: locales.merge("sv" => locales["de"])) do |root|
        seed(root)
        write_state(root, "menu.sv.json", "menu.gone" => tracked("a", "b"))
        sv = snapshot(root).fetch("menu.sv.json")

        manager(root).translate!(locale: "de")

        expect(read_state(root, "menu.de.json").keys).to eq(%w[menu.close menu.open])
        expect(snapshot(root).fetch("menu.sv.json")).to eq(sv)
      end
    end

    it "touches only the named keys with force_keys" do
      with_app(config:, locales:) do |root|
        seed(root)
        menu = snapshot(root).fetch("menu.de.json")
        stub_llm_chat { |**| { "page.title" => "Neu" } }
        mgr = manager(root)

        mgr.translate!(locale: "de", force_keys: ["page.title"])

        expect(read_state(root, "page.de.json")).to eq("page.title" => tracked("Title", "Neu"))
        expect(snapshot(root).fetch("menu.de.json")).to eq(menu)
        expect(mgr.state_changes).to eq({})
      end
    end

    it "refuses the source locale, as accept_edits! does" do
      with_app(config:, locales:) do |root|
        write_state(root, "menu.en.json", "menu.open" => { "source_hash" => "stale000" })

        expect { manager(root).translate!(locale: "en") }.to raise_error(Locallingo::Error, /en is the source locale/)
        expect { manager(root).accept_edits!(locale: "en", all: true) }
          .to raise_error(Locallingo::Error, /en is the source locale/)
      end
    end
  end

  describe "a manual entry whose value was removed" do
    let(:entry) { tracked("Close", "Zu").merge("manual" => true) }

    before { locales["de"]["menu"].delete("close") }

    it "survives translate and sync, is not machine-filled, and missing names the way out" do
      with_app(config:, locales:) do |root|
        write_state(root, "menu.de.json", "menu.close" => entry, "menu.open" => tracked("Open", "Öffnen"))
        write_state(root, "page.de.json", "page.title" => tracked("Title", "Titel"))
        stub_llm_missing_credentials

        manager(root).translate!
        manager(root).sync_state!

        expect(read_state(root, "menu.de.json").fetch("menu.close")).to eq(entry)
        expect(manager(root).validate).to contain_exactly(
          a_hash_including(type: :missing, key: "menu.close",
                           suggestion: a_string_including("--force-key menu.close --include-manual"))
        )
      end
    end

    it "is not marked current by sync when it is outdated: there is no translation to accept" do
      with_app(config:, locales:) do |root|
        outdated = entry.merge("source_hash" => "stale000")
        write_state(root, "menu.de.json", "menu.close" => outdated)

        expect(manager(root).sync_state!.marked_current).to eq("de" => [])
        expect(read_state(root, "menu.de.json").fetch("menu.close")).to eq(outdated)
      end
    end
  end

  describe "source-locale state files" do
    def seed_source(root)
      manager(root).sync_state!
      write_state(root, "menu.en.json", "menu.old" => { "source_hash" => "1" })
      File.write(File.join(root, ".i18n-state", "page.en.json"), "{ broken")
    end

    it "are never written" do
      with_app(config:, locales:) do |root|
        result = manager(root).sync_state!

        expect(snapshot(root).keys).to contain_exactly("menu.de.json", "page.de.json")
        expect(result.state.keys).to eq(%w[de])
        expect(result.removed_files).to eq([])
      end
    end

    it "are reported by state_drift only, and do not stop translate" do
      with_app(config:, locales:) do |root|
        seed_source(root)
        before = snapshot(root)

        manager(root).translate!

        expect(snapshot(root)).to eq(before)
        expect(manager(root).validate).to contain_exactly(
          a_hash_including(type: :state_drift, locale: "en", key: "menu.en.json",
                           suggestion: a_string_including("lingo normalize")),
          a_hash_including(type: :state_drift, locale: "en", key: "page.en.json")
        )
      end
    end

    it "are removed and named by sync and normalize, malformed ones included; a dry run only names them" do
      files = %w[menu.en.json page.en.json]
      with_app(config:, locales:) do |root|
        seed_source(root)

        expect(manager(root, dry_run: true).sync_state!.removed_files).to eq(files)
        expect(manager(root, dry_run: true).normalize_state!).to eq("en" => files, "de" => [])
        expect(snapshot(root).keys).to include(*files)

        expect(manager(root).normalize_state!).to eq("en" => files, "de" => [])
        expect(snapshot(root).keys).to contain_exactly("menu.de.json", "page.de.json")

        seed_source(root)
        expect(manager(root).sync_state!.removed_files).to eq(files)
        expect(snapshot(root).keys).to contain_exactly("menu.de.json", "page.de.json")
      end
    end

    it "are kept when the source locale is also a target" do
      with_app(config: config.merge("target_locales" => %w[en de]), locales:) do |root|
        manager(root).sync_state!

        expect(manager(root).sync_state!.removed_files).to eq([])
        expect(manager(root).normalize_state!).to eq("en" => [], "de" => [])
        expect(snapshot(root).keys).to include("menu.en.json", "menu.de.json")
        expect(drift(root)).to eq([])
      end
    end
  end

  describe "#sync_state! on outdated translations" do
    it "marks them current and names them" do
      with_app(config:, locales:) do |root|
        seed(root)
        write_state(root, "page.de.json", "page.title" => { "source_hash" => "stale000", "target_hash" => "cafecafe" })

        result = manager(root).sync_state!

        expect(result.marked_current).to eq("de" => ["page.title"])
        expect(result.recorded).to eq("de" => ["menu.close"])
        expect(result.pruned).to eq("de" => ["menu.gone"])
        expect(read_state(root, "page.de.json"))
          .to eq("page.title" => { "source_hash" => hash("Title"), "target_hash" => "cafecafe" })
        expect(manager(root).sync_state!.marked_current).to eq("de" => [])
      end
    end
  end

  describe "#sync_state! with a locale" do
    let(:config) { { "target_locales" => %w[de sv] } }

    it "syncs only that locale and leaves the source locale's files" do
      with_app(config:, locales: locales.merge("sv" => locales["de"])) do |root|
        seed(root)
        write_state(root, "menu.sv.json", "menu.open" => { "source_hash" => "stale000", "target_hash" => "1" })
        write_state(root, "menu.en.json", "menu.open" => { "source_hash" => "1" })
        others = snapshot(root).slice("menu.sv.json", "menu.en.json")

        result = manager(root).sync_state!(locale: "de")

        expect(result.pruned).to eq("de" => ["menu.gone"])
        expect(snapshot(root)).to include(others)
        expect { manager(root).sync_state!(locale: "en") }.to raise_error(Locallingo::Error, /source locale/)
        expect { manager(root).sync_state!(locale: "sw") }
          .to raise_error(Locallingo::Error, /sw is not one of the configured target_locales/)
        expect(snapshot(root)).to include(others)
      end
    end
  end

  describe "#validate with state_drift" do
    it "names every entry translate would change, and nothing once it has run" do
      with_app(config:, locales:) do |root|
        seed(root)

        expect(drift(root)).to eq([%w[de menu.gone], %w[de menu.close]])
        manager(root).translate!
        expect(drift(root)).to eq([])
      end
    end

    it "suggests translate, never sync, and says what a lost entry may have held" do
      with_app(config:, locales:) do |root|
        write_state(root, "menu.de.json", "menu.gone" => tracked("a", "b").merge("manual" => true),
                                          "menu.open" => tracked("Open", "Öffnen"))
        write_state(root, "page.de.json", "page.title" => tracked("Title", "Titel"))

        dead, untracked = manager(root).validate.select { |v| v[:type] == :state_drift }.map { |v| v[:suggestion] }

        expect(dead).to include("lingo translate --locale de", "the entry is manual", "accept-edits")
        expect(untracked).to include("restore it from version control", "accept-edits --locale de --key menu.close",
                                     "lingo translate --locale de")
        expect([dead, untracked].join).not_to include("sync")
      end
    end

    it "leaves accept-edits out while the manual_edits validator, which that command needs, is off" do
      with_app(config: config.merge("validators" => { "state_drift" => true }), locales:) do |root|
        write_state(root, "menu.de.json", "menu.gone" => tracked("a", "b").merge("manual" => true))

        expect(manager(root).validate.map { |v| v[:suggestion] }.join).not_to include("accept-edits")
      end
    end

    it "is off by default" do
      with_app(config: { "target_locales" => %w[de] }, locales:) do |root|
        write_state(root, "menu.de.json", "menu.gone" => tracked("a", "b"))
        write_state(root, "menu.en.json", "menu.open" => tracked("a", "b"))

        expect(manager(root).validate).to eq([])
      end
    end
  end
end
