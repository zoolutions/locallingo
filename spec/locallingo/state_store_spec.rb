# frozen_string_literal: true

require "spec_helper"

RSpec.describe Locallingo::StateStore do
  describe "#save" do
    it "does not rewrite a namespace file whose content is unchanged" do
      Dir.mktmpdir("locallingo-state") do |dir|
        store = described_class.new(dir)
        store.save("de", { "a.x" => { "source_hash" => "11111111" } })

        file = File.join(dir, "a.de.json")
        File.utime(Time.at(0), Time.at(0), file)

        store.save("de", { "a.x" => { "source_hash" => "11111111" } })

        expect(File.mtime(file)).to eq(Time.at(0))
      end
    end

    it "writes state files with a trailing final newline" do
      Dir.mktmpdir("locallingo-state") do |dir|
        store = described_class.new(dir)
        store.save("de", { "a.x" => { "source_hash" => "11111111" } })

        expect(File.read(File.join(dir, "a.de.json"))).to end_with("}\n")
      end
    end

    it "does not rewrite a file that already ends with a trailing newline" do
      Dir.mktmpdir("locallingo-state") do |dir|
        store = described_class.new(dir)
        file = File.join(dir, "a.de.json")
        content = JSON.pretty_generate({ "a.x" => { "source_hash" => "11111111" } })
        File.write(file, "#{content}\n")
        File.utime(Time.at(0), Time.at(0), file)

        store.save("de", { "a.x" => { "source_hash" => "11111111" } })

        expect(File.mtime(file)).to eq(Time.at(0))
      end
    end

    it "rewrites when content changed" do
      Dir.mktmpdir("locallingo-state") do |dir|
        store = described_class.new(dir)
        store.save("de", { "a.x" => { "source_hash" => "11111111" } })

        store.save("de", { "a.x" => { "source_hash" => "22222222" } })

        expect(store.load("de").dig("a.x", "source_hash")).to eq("22222222")
      end
    end

    it "deletes namespace files whose keys are all gone" do
      Dir.mktmpdir("locallingo-state") do |dir|
        store = described_class.new(dir)
        store.save("de", { "a.x" => { "source_hash" => "11111111" }, "b.y" => { "source_hash" => "22222222" } })

        store.save("de", { "b.y" => { "source_hash" => "22222222" } })

        expect(File).not_to exist(File.join(dir, "a.de.json"))
        expect(File).to exist(File.join(dir, "b.de.json"))
      end
    end
  end

  # Raw JSON helpers: state files written by hand, in any key order.
  def write_raw(dir, name, entries) = File.write(File.join(dir, name), "#{JSON.pretty_generate(entries)}\n")
  def freeze_mtime(dir, name) = File.utime(Time.at(0), Time.at(0), File.join(dir, name))
  def mtime(dir, name) = File.mtime(File.join(dir, name))

  describe "#save across namespaces" do
    it "leaves another namespace's unsorted file alone when its parsed content is unchanged" do
      Dir.mktmpdir("locallingo-state") do |dir|
        write_raw(dir, "alpha.fr.json", "alpha.b" => { "source_hash" => "00000002" },
                                        "alpha.a" => { "source_hash" => "00000001" })
        write_raw(dir, "beta.fr.json", "beta.a" => { "source_hash" => "0000000b" })
        before = File.read(File.join(dir, "alpha.fr.json"))
        freeze_mtime(dir, "alpha.fr.json")
        store = described_class.new(dir)

        state = store.load("fr")
        state["beta.c"] = { "source_hash" => "0000000c" }
        store.save("fr", state)

        expect(File.read(File.join(dir, "alpha.fr.json"))).to eq(before)
        expect(mtime(dir, "alpha.fr.json")).to eq(Time.at(0))
        expect(JSON.parse(File.read(File.join(dir, "beta.fr.json"))).keys).to eq(%w[beta.a beta.c])
      end
    end

    it "writes a changed file in canonical form (sorted keys, trailing newline)" do
      Dir.mktmpdir("locallingo-state") do |dir|
        write_raw(dir, "alpha.fr.json", "alpha.b" => { "source_hash" => "00000002" })
        store = described_class.new(dir)

        store.save("fr", { "alpha.b" => { "source_hash" => "00000002" }, "alpha.a" => { "source_hash" => "1" } })

        expected = JSON.pretty_generate({ "alpha.a" => { "source_hash" => "1" },
                                          "alpha.b" => { "source_hash" => "00000002" } })
        expect(File.read(File.join(dir, "alpha.fr.json"))).to eq("#{expected}\n")
      end
    end

    it "keeps manual and target_hash in an untouched non-canonical file" do
      Dir.mktmpdir("locallingo-state") do |dir|
        entry = { "source_hash" => "00000001", "target_hash" => "cafecafe", "manual" => true }
        write_raw(dir, "alpha.fr.json", "alpha.z" => { "source_hash" => "2" }, "alpha.a" => entry)
        store = described_class.new(dir)

        state = store.load("fr")
        state["beta.a"] = { "source_hash" => "3" }
        store.save("fr", state)

        expect(store.load("fr")["alpha.a"]).to eq(entry)
      end
    end
  end

  describe "#save with a key in more than one file" do
    it "raises naming the key and both files, and writes nothing" do
      Dir.mktmpdir("locallingo-state") do |dir|
        write_raw(dir, "alpha.fr.json", "alpha.a" => { "source_hash" => "00000001" })
        write_raw(dir, "beta.fr.json", "beta.a" => { "source_hash" => "0000000b" },
                                       "alpha.a" => { "source_hash" => "ffffffff" })
        before = Dir.glob(File.join(dir, "*")).to_h { |f| [f, File.read(f)] }

        expect { described_class.new(dir).save("fr", "alpha.a" => { "source_hash" => "2" }) }
          .to raise_error(Locallingo::Error, /alpha\.a.*alpha\.fr\.json and beta\.fr\.json/)
        expect(Dir.glob(File.join(dir, "*")).to_h { |f| [f, File.read(f)] }).to eq(before)
      end
    end
  end

  describe "#load with a key in more than one file" do
    it "raises naming the key and both files" do
      Dir.mktmpdir("locallingo-state") do |dir|
        write_raw(dir, "alpha.fr.json", "alpha.a" => { "source_hash" => "00000001" })
        write_raw(dir, "beta.fr.json", "beta.a" => { "source_hash" => "0000000b" },
                                       "alpha.a" => { "source_hash" => "ffffffff" })

        expect { described_class.new(dir).load("fr") }.to raise_error(
          Locallingo::Error, /alpha\.a.*alpha\.fr\.json and beta\.fr\.json/
        )
      end
    end

    it "does not rewrite either file" do
      Dir.mktmpdir("locallingo-state") do |dir|
        write_raw(dir, "alpha.fr.json", "alpha.a" => { "source_hash" => "00000001" })
        write_raw(dir, "beta.fr.json", "alpha.a" => { "source_hash" => "ffffffff" })
        before = Dir.glob(File.join(dir, "*")).to_h { |f| [f, File.read(f)] }

        expect { described_class.new(dir).load("fr") }.to raise_error(Locallingo::Error)
        expect(Dir.glob(File.join(dir, "*")).to_h { |f| [f, File.read(f)] }).to eq(before)
      end
    end
  end

  describe "state files with non-ASCII keys" do
    around do |example|
      external = Encoding.default_external
      silence = $VERBOSE
      $VERBOSE = nil
      Encoding.default_external = Encoding::US_ASCII
      example.run
    ensure
      Encoding.default_external = external
      $VERBOSE = silence
    end

    it "reads them as UTF-8 whatever the process locale" do
      Dir.mktmpdir("locallingo-state") do |dir|
        File.write(File.join(dir, "größe.fr.json"), "#{JSON.pretty_generate("größe.a" => { "source_hash" => "1" })}\n",
                   encoding: "UTF-8")
        store = described_class.new(dir)

        expect(store.load("fr")).to eq("größe.a" => { "source_hash" => "1" })
        expect(store.normalize("fr")).to eq([])
      end
    end
  end

  describe "#load with a corrupted file" do
    it "raises Locallingo::Error naming the file instead of resetting state" do
      Dir.mktmpdir("locallingo-state") do |dir|
        File.write(File.join(dir, "alpha.fr.json"), "{ \"alpha.a\": ")

        expect { described_class.new(dir).load("fr") }
          .to raise_error(Locallingo::Error, /Corrupted state file alpha\.fr\.json/)
      end
    end
  end

  describe "#load with a file that is not a JSON object" do
    it "raises Locallingo::Error naming the file" do
      Dir.mktmpdir("locallingo-state") do |dir|
        File.write(File.join(dir, "alpha.fr.json"), "[1, 2]\n")

        expect { described_class.new(dir).load("fr") }
          .to raise_error(Locallingo::Error, /alpha\.fr\.json.*JSON object/)
      end
    end
  end

  describe "a key misplaced in another namespace's file" do
    it "is loaded, then moved to its own file by the next save with manual and target_hash intact" do
      Dir.mktmpdir("locallingo-state") do |dir|
        entry = { "source_hash" => "00000001", "target_hash" => "cafecafe", "manual" => true }
        write_raw(dir, "beta.fr.json", "beta.a" => { "source_hash" => "0000000b" }, "alpha.a" => entry)
        store = described_class.new(dir)

        state = store.load("fr")
        moves = store.save("fr", state)

        expect(state["alpha.a"]).to eq(entry)
        expect(moves).to eq([["alpha.a", "beta.fr.json", "alpha.fr.json"]])
        expect(JSON.parse(File.read(File.join(dir, "alpha.fr.json")))).to eq("alpha.a" => entry)
        expect(JSON.parse(File.read(File.join(dir, "beta.fr.json")))).to eq("beta.a" => { "source_hash" => "0000000b" })
      end
    end

    it "reports no moves when every key is in its own file" do
      Dir.mktmpdir("locallingo-state") do |dir|
        store = described_class.new(dir)

        expect(store.save("fr", { "alpha.a" => { "source_hash" => "a" } })).to eq([])
      end
    end
  end

  describe "#normalize" do
    let(:manual) { { "source_hash" => "00000001", "target_hash" => "cafecafe", "manual" => true } }

    def seed(dir)
      write_raw(dir, "alpha.fr.json", "alpha.b" => { "source_hash" => "2" }, "alpha.a" => manual)
      File.write(File.join(dir, "beta.fr.json"), "#{JSON.generate("beta.a" => { "source_hash" => "b" })}\n")
      write_raw(dir, "gamma.fr.json", "gamma.a" => { "source_hash" => "g" })
      freeze_mtime(dir, "gamma.fr.json")
    end

    it "rewrites only the non-canonical files and changes no parsed content" do
      Dir.mktmpdir("locallingo-state") do |dir|
        seed(dir)
        store = described_class.new(dir)
        before = store.load("fr")

        expect(store.normalize("fr")).to eq(%w[alpha.fr.json beta.fr.json])
        expect(store.load("fr")).to eq(before)
        expect(store.load("fr")["alpha.a"]).to eq(manual)
        expect(mtime(dir, "gamma.fr.json")).to eq(Time.at(0))
        expect(store.normalize("fr")).to eq([])
      end
    end

    it "lists the files without writing them on a dry run" do
      Dir.mktmpdir("locallingo-state") do |dir|
        seed(dir)
        before = Dir.glob(File.join(dir, "*")).to_h { |f| [f, File.read(f)] }
        store = described_class.new(dir)

        expect(store.normalize("fr", dry_run: true)).to eq(%w[alpha.fr.json beta.fr.json])
        expect(Dir.glob(File.join(dir, "*")).to_h { |f| [f, File.read(f)] }).to eq(before)
      end
    end

    it "moves a misplaced key to its own file and removes a file left empty" do
      Dir.mktmpdir("locallingo-state") do |dir|
        write_raw(dir, "beta.fr.json", "alpha.a" => manual)
        store = described_class.new(dir)

        expect(store.normalize("fr")).to eq(%w[alpha.fr.json beta.fr.json])
        expect(File).not_to exist(File.join(dir, "beta.fr.json"))
        expect(store.load("fr")).to eq("alpha.a" => manual)
      end
    end

    it "does not touch another locale's files" do
      Dir.mktmpdir("locallingo-state") do |dir|
        File.write(File.join(dir, "alpha.de.json"), JSON.generate("alpha.a" => { "source_hash" => "1" }))

        expect(described_class.new(dir).normalize("fr")).to eq([])
        expect(File.read(File.join(dir, "alpha.de.json"))).to eq(JSON.generate("alpha.a" => { "source_hash" => "1" }))
      end
    end
  end
end
