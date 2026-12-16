# frozen_string_literal: true

require "spec_helper"

RSpec.describe Locallingo::Glossary do
  subject(:glossary) { described_class.new(entries) }

  let(:entries) do
    {
      "Acme" => "the product name; never translate",
      "order line" => {
        "meaning" => "one item on an order",
        "targets" => { "fr" => "ligne de commande", "de" => "Bestellposition" }
      },
      "Größe" => { "targets" => { "en" => "size" } },
      "C++" => { "targets" => { "de" => "C++" } }
    }
  end

  describe "#check" do
    it "returns nothing when the translation contains the target" do
      expect(glossary.check(source: "Add an order line", translation: "Ajouter une ligne de commande", locale: "fr"))
        .to eq([])
    end

    it "returns the term whose target is missing from the translation" do
      expect(glossary.check(source: "Add an order line", translation: "Ajouter une ligne", locale: "fr"))
        .to eq(["order line"])
    end

    it "matches the source term case-insensitively on whole words only" do
      expect(glossary.check(source: "ORDER LINE total", translation: "Total", locale: "fr")).to eq(["order line"])
      expect(glossary.check(source: "reorder lines", translation: "Total", locale: "fr")).to eq([])
    end

    it "matches the target case-insensitively as a substring, so compounds and inflections pass" do
      expect(glossary.check(source: "Order line", translation: "Die BESTELLPOSITIONEN", locale: "de")).to eq([])
      expect(glossary.check(source: "Order line", translation: "Neue Bestellpositionsnummer", locale: "de")).to eq([])
    end

    it "ignores whitespace differences and folds case beyond ASCII" do
      expect(glossary.check(source: "Die GRÖSSE", translation: "the Size", locale: "en")).to eq([])
      expect(glossary.check(source: "an order\n line", translation: "une ligne  de\tcommande", locale: "fr")).to eq([])
    end

    it "treats non-breaking and narrow no-break spaces as spaces" do
      expect(glossary.check(source: "Add an order\u00a0line", translation: "Ajouter une ligne de\u00a0commande",
                            locale: "fr")).to eq([])
      expect(glossary.check(source: "Add an order line", translation: "Ajouter une ligne\u202fde commande",
                            locale: "fr")).to eq([])
    end

    it "ignores a term that appears only in an interpolation placeholder or HTML markup" do
      glossary = described_class.new("account" => { "targets" => { "fr" => "compte" } })

      expect(glossary.check(source: "Welcome, %{account}!", translation: "Bienvenue, %{account} !", locale: "fr"))
        .to eq([])
      expect(glossary.check(source: "Hi %<account>s", translation: "Salut %<account>s", locale: "fr")).to eq([])
      expect(glossary.check(source: '<a href="/account">Settings</a>', translation: '<a href="/account">Réglages</a>',
                            locale: "fr")).to eq([])
      expect(glossary.check(source: "Your account", translation: "Votre %{account}", locale: "fr")).to eq(["account"])
    end

    it "ignores a term that appears only in a URL, a Markdown link target or an email address" do
      glossary = described_class.new("account" => { "targets" => { "fr" => "compte" } })

      expect(glossary.check(source: "See [your settings](/account/settings)",
                            translation: "Voir [vos réglages](/account/settings)", locale: "fr")).to eq([])
      expect(glossary.check(source: "Visit https://acme.com/account today",
                            translation: "Visitez https://acme.com/account", locale: "fr")).to eq([])
      expect(glossary.check(source: "Mail account@acme.com", translation: "Écrivez à account@acme.com", locale: "fr"))
        .to eq([])
      expect(glossary.check(source: "See [your account](/account)", translation: "Voir [vos réglages](/account)",
                            locale: "fr")).to eq(["account"])
    end

    it "keeps text that touches a URL or an email address in a script written without spaces" do
      glossary = described_class.new("account" => { "targets" => { "zh" => "账户", "ja" => "アカウント" } })

      expect(glossary.check(source: "Visit https://acme.com to see your account",
                            translation: "请访问https://acme.com查看您的账户", locale: "zh")).to eq([])
      expect(glossary.check(source: "Mail help@acme.com about your account",
                            translation: "有关账户的问题请发邮件至help@acme.com获取帮助", locale: "zh")).to eq([])
      expect(glossary.check(source: "Your account: see https://acme.com/help",
                            translation: "アカウントについてはhttps://acme.com/helpをご覧ください", locale: "ja")).to eq([])
      expect(glossary.check(source: "Your account: see https://acme.com/help",
                            translation: "詳しくはhttps://acme.com/helpをご覧ください", locale: "ja")).to eq(["account"])
    end

    it "finds a target split by inline tags, whether a tag stands for a space or for nothing" do
      expect(glossary.check(source: "Order line", translation: "Bestell<wbr>position", locale: "de")).to eq([])
      expect(glossary.check(source: "Order line", translation: "ligne<br>de com<wbr>mande", locale: "fr")).to eq([])
      expect(glossary.check(source: "Order line", translation: "une <b>ligne</b> de commande", locale: "fr")).to eq([])
    end

    it "never joins the words of the translation to find a target" do
      glossary = described_class.new("sound" => { "targets" => { "fr" => "son" } },
                                     "account" => { "targets" => { "de" => "Konto" } })

      expect(glossary.check(source: "Sound settings", translation: "Ils ont modifié les réglages audio", locale: "fr"))
        .to eq(["sound"])
      expect(glossary.check(source: "Your account", translation: "Ihr Balkon to go", locale: "de")).to eq(["account"])
      expect(glossary.check(source: "Sound settings", translation: "Réglages de nos<br>ondes", locale: "fr"))
        .to eq(["sound"])
      expect(glossary.check(source: "Sound settings", translation: "<p>Réglages de nos</p><p>ondes</p>", locale: "fr"))
        .to eq(["sound"])
      ["<nav>", "<aside>", "<option>", "<img src=x>", "<figure>", "<tbody>", "<button>", "<picture>"].each do |tag|
        expect(glossary.check(source: "Sound settings", translation: "nos#{tag}ondes", locale: "fr")).to eq(["sound"])
      end
      expect(glossary.check(source: "Sound settings", translation: "nos<p-x>ondes", locale: "fr")).to eq([])
      expect(described_class.new(entries).check(source: "Order line", translation: "ligne de comman de", locale: "fr"))
        .to eq(["order line"])
    end

    it "strips a URL whose path holds non-ASCII Latin letters" do
      glossary = described_class.new("account" => { "targets" => { "fr" => "compte" } })

      expect(glossary.check(source: "See https://acme.com/café/account", translation: "Voir https://acme.com/café/account",
                            locale: "fr")).to eq([])
    end

    it "reads %<name>s in the translation as a placeholder only when the source has it" do
      glossary = described_class.new("sound" => { "targets" => { "fr" => "son" } })

      expect(glossary.check(source: "Sound %<p>s settings", translation: "le %<p>son", locale: "fr")).to eq(["sound"])
      expect(glossary.check(source: "Sound settings", translation: "Remise 50%<br>son", locale: "fr")).to eq([])
      expect(glossary.check(source: "Sound settings", translation: "Remise 50%<b>son</b>", locale: "fr")).to eq([])
    end

    it "never reads a percent sign after a number as a placeholder, in the source either" do
      glossary = described_class.new("sale" => { "targets" => { "fr" => "Solde" } },
                                     "order line" => { "targets" => { "de" => "Bestellposition" } })

      expect(glossary.check(source: "Sale: 50%<br>Save now", translation: "Remise 50%<br>Solde", locale: "fr"))
        .to eq([])
      expect(glossary.check(source: "Discount 50%<br>Order line", translation: "Rabatt 50%<br>falsch", locale: "de"))
        .to eq(["order line"])
      expect(glossary.check(source: "Discount 50 %<br>Order line", translation: "Rabatt 50 %<br>falsch", locale: "de"))
        .to eq(["order line"])
      expect(glossary.check(source: "Sale: 50\u00a0%<br>Save now", translation: "Remise 50\u00a0%<br>Solde",
                            locale: "fr")).to eq([])
    end

    it "reads the given patterns on the raw text of both sides, before tags go" do
      glossary = described_class.new("sound" => { "targets" => { "fr" => "son" } })

      expect(glossary.check(source: "Press <code>sound</code>", translation: "Appuyez sur <code>sound</code>",
                            locale: "fr", ignore: [%r{<code>.*?</code>}])).to eq([])
    end

    it "reads a placeholder as a word of its own, so it never joins the words around it" do
      glossary = described_class.new("sound" => { "targets" => { "fr" => "son" } })

      expect(glossary.check(source: "Sound %<x>s", translation: "nos%<x>sondes", locale: "fr")).to eq(["sound"])
      expect(glossary.check(source: "Sound %<x>.2s", translation: "nos%<x>.2sondes", locale: "fr")).to eq(["sound"])
      expect(glossary.check(source: "Sound %{x}", translation: "nos%{x}ondes", locale: "fr")).to eq(["sound"])
      expect(glossary.check(source: "Sound {{x}}", translation: "nos{{x}}ondes", locale: "fr",
                            ignore: [/\{\{[^}]*\}\}/])).to eq(["sound"])
    end

    it "ignores the matches of the given patterns too" do
      glossary = described_class.new("item" => { "targets" => { "de" => "Artikel" } })

      expect(glossary.check(source: "Your {{ item.name }}", translation: "Ihr {{ item.name }}", locale: "de",
                            ignore: [/\{\{.*?\}\}/m])).to eq([])
      expect(glossary.check(source: "Your {{ item.name }}", translation: "Ihr {{ item.name }}", locale: "de"))
        .to eq(["item"])
    end

    it "matches a term that ends in a non-word character" do
      expect(glossary.check(source: "Learn C++ today", translation: "Lerne heute", locale: "de")).to eq(["C++"])
      expect(glossary.check(source: "Learn C++ today", translation: "Lerne C++ heute", locale: "de")).to eq([])
    end

    it "skips the check for a locale with no target" do
      expect(glossary.check(source: "Add an order line", translation: "Lägg till", locale: "sv")).to eq([])
    end

    it "never checks a String (hint-only) entry" do
      expect(glossary.check(source: "Acme rocks", translation: "Ça roule", locale: "fr")).to eq([])
    end
  end

  describe "#targets_for" do
    it "maps each term with a target for the locale to that target" do
      expect(glossary.targets_for("de")).to eq("order line" => "Bestellposition", "C++" => "C++")
      expect(glossary.targets_for(:fr)).to eq("order line" => "ligne de commande")
      expect(glossary.targets_for("sv")).to eq({})
    end
  end

  describe "#prompt_lines" do
    it "renders a String entry exactly as before" do
      expect(glossary.prompt_lines("fr").first).to eq('- "Acme" = the product name; never translate')
    end

    it "renders the target for the locale being translated only" do
      lines = glossary.prompt_lines("fr")

      expect(lines).to include('- "order line" = one item on an order (use exactly: "ligne de commande")')
      expect(lines.join("\n")).not_to include("Bestellposition")
    end

    it "renders an entry with no meaning and no target for the locale as the bare term" do
      expect(glossary.prompt_lines("fr")).to include('- "Größe"')
      expect(glossary.prompt_lines("en")).to include('- "Größe" (use exactly: "size")')
    end
  end

  describe ".validate!" do
    it "returns the entries when they are well formed" do
      expect(described_class.validate!(entries)).to equal(entries)
    end

    it "accepts a hint-only term holding markup, which is never enforced" do
      expect(described_class.validate!("support@acme.com" => "our help desk address")).to be_a(Hash)
    end

    it "accepts nil as an empty glossary" do
      expect(described_class.new(nil).prompt_lines("fr")).to eq([])
    end

    {
      "a list instead of a mapping" => ["order line"],
      "an unknown key" => { "order line" => { "target" => { "fr" => "ligne" } } },
      "targets that are not a mapping" => { "order line" => { "targets" => "ligne" } },
      "a blank target" => { "order line" => { "targets" => { "fr" => " " } } },
      "a non-String target" => { "order line" => { "targets" => { "fr" => 3 } } },
      "a non-String meaning" => { "order line" => { "meaning" => ["x"] } },
      "a blank term" => { " " => "nothing" },
      "a hint that is neither a String nor a mapping" => { "order line" => 3 },
      "an empty hint (YAML `term:`)" => { "order line" => nil },
      "a locale YAML read as a boolean" => { "order line" => { "targets" => { false => "ikke" } } },
      "a Symbol entry key" => { "order line" => { targets: { "fr" => "ligne" } } },
      "a target holding markup" => { "Acme" => { "targets" => { "fr" => "<b>Acme</b>" } } },
      "a target holding a placeholder" => { "name" => { "targets" => { "fr" => "%{name}" } } },
      "an enforced term holding an email address" => { "support@acme.com" => { "targets" => { "fr" => "support" } } }
    }.each do |description, malformed|
      it "raises Locallingo::Error on #{description}" do
        expect { described_class.validate!(malformed) }.to raise_error(Locallingo::Error, /glossary/)
      end
    end
  end
end
