# Locallingo

AI-assisted i18n translation, drift detection, and quality linting on top of
[i18n-tasks](https://github.com/glebm/i18n-tasks) — packaged as a gem so the same
toolchain works across every app instead of being copy-pasted (and forking) per
repo.

Locallingo:

- **Translates** missing/changed keys through [RubyLLM](https://github.com/crmne/ruby_llm)
  (OpenAI, Anthropic, Google, … — you pick the provider/model).
- **Detects drift** with per-key source hashes, so only genuinely
  missing/outdated keys are re-translated.
- **Validates** translation completeness for CI (missing, outdated, and optional
  duplicate-value / manual-edit checks).
- **Lints quality** — static rules, terminology lists, optional British-spelling
  drift, plus an optional AI review.
- Ships **RuboCop cops** that enforce fully-qualified i18n keys and locale-aware
  date formatting.

Everything app-specific lives in `.locallingo.yml` — target locales, provider and
model, prompt context/glossary, per-language style guides, which validators and
quality rules run, and post-translate hooks — with a default block plus optional
per-package overrides.

## Installation

```ruby
# Gemfile
group :development do
  gem "locallingo"
end
```

Provider credentials come from ENV (e.g. `OPENAI_API_KEY`, `ANTHROPIC_API_KEY`)
or from Ruby, for apps whose keys live elsewhere (Rails credentials, an app
config object, a vault):

```ruby
Locallingo.configure do |config|
  config.anthropic_api_key = "sk-ant-..."            # a String…
  config.openai_api_key = -> { AppConf.openai_key }  # …or a lazy callable
end
```

Put that in a `.locallingo.rb` file next to `.locallingo.yml` and the `lingo`
CLI loads it on start — no Rails boot required. A key set via
`Locallingo.configure` wins over one set through `RubyLLM.configure`, which
wins over ENV. Locallingo never stores keys itself. `configure` publishes the
settings frozen: change them by calling it again, never by writing to
`Locallingo.settings`. Nothing else needs calling at boot. With String keys
the settings are Ractor-shareable; a callable key is kept as it is (resolved on
every use, so it may close over a logger or a vault client), which keeps the
settings readable on the main Ractor only.

## Configuration

Create `.locallingo.yml` at your app root:

```yaml
defaults:
  source_locale: en
  target_locales: [de, sv]

  provider: openai            # any RubyLLM provider
  translate:
    model: gpt-5-mini
  quality:
    model: gpt-4o-mini
    terminology: business     # "business" | "banking" | path/to/terms.yml
    british_spellings: false

  context: "Acme, a business application"
  glossary:
    entity: "business/company account holder"   # a hint for the prompt
    "order line":                                # a hint plus an enforced term per locale
      meaning: "one item on an order"
      targets: { de: "Bestellposition", sv: "orderrad" }
  language_guides:
    de: config/locales/.guides/de.md   # inline text or `file:` path

  validators:
    missing: true
    outdated: true
    duplicate_values: true    # flags non-AR keys duplicating an AR attribute value
    manual_edits: false       # protects hand-edited target values
    state_format: true        # flags state files not in canonical form
    state_drift: false        # flags state that does not match the locale files

  strict:
    strict:     [missing, outdated, state_format, state_drift]
    strict_all: [missing, outdated, duplicate_value, state_format, state_drift]

  after_translate:
    - "bundle exec i18n-tasks normalize -p"

# Optional per-location overrides (each inherits `defaults`):
packages: []
#  - path: engines/billing
#    context: "the billing engine"
#    target_locales: [de]
```

With no `packages:`, the whole app uses `defaults` — the common case.

### Glossary targets

A glossary value is a hint the prompt shows the model, as before. A mapping
with `targets` also names the exact term per locale, and enforces it: when a
source text contains the term (whole words, case-insensitive), its translation
must contain that locale's target (case-insensitive substring, so inflected and
compound forms such as `Bestellpositionen` pass). A translation missing that
target is re-requested in the omitted-key rounds, then reported as failed and not
written: `lingo translate` prints `- de: orders.add (glossary: order line)`,
and `Translator::Result#rejections` holds `{ "orders.add" => { "glossary" =>
["order line"] } }`. Only the target for the locale being translated is put in
the prompt. Interpolation placeholders (`%{account}`, and the `%<account>s`
placeholders the source holds), HTML tags, Markdown link targets, URLs, email
addresses and, in `Translator`, the `placeholders:` matches are left out of the
match, so an enforced term and its targets must be plain text. In a translation
a placeholder or a line-breaking or block tag (`<br>`, `<p>`) separates words,
and a target may run across any other tag (`ligne<br>de com<wbr>mande` holds
`ligne de commande`).
Matching folds case and any Unicode space but does no Unicode normalization,
so write targets in composed form (NFC). A malformed entry (unknown key,
`targets` not a mapping, a blank or non-plain-text target, an enforced term
holding markup) raises `Locallingo::Error` before any
provider call.

## CLI

```bash
lingo status                       # translation status per locale
lingo translate --locale de        # translate missing/changed keys, and bring state in step with the files
lingo translate --force            # re-translate everything
lingo translate --force-key a.b.c  # re-translate one key (skips manual; add --include-manual)
lingo validate --strict            # CI gate (exit 1 on strict-tier issues)
lingo validate --strict-all        # stricter CI gate
lingo quality --ai                 # quality linting (+ optional AI pass)
lingo quality --ai --prefix yoga.  # lint one namespace
lingo fix-quality --locale en      # auto-fix fixable issues
lingo accept-edits --locale de     # protect hand-edited translations (drifted keys only)
lingo accept-edits --key a.b.c     # protect a specific key
lingo accept-edits --all           # protect everything (initial adoption)
lingo sync                         # after a source edit that needs no new translation: mark outdated keys current
lingo normalize                    # rewrite state files in canonical form (--dry-run lists them)
lingo hash                         # source-translation fingerprint
```

Add `--package engines/billing` to any command to scope it to a package.

State files (`.i18n-state/<namespace>.<locale>.json`) are rewritten only when
their parsed content changes, so a run never re-sorts a namespace it did not
touch. `lingo normalize` puts them all in canonical form (sorted keys, each key
in its own namespace's file), and the `state_format` validator (on, and in both
strict tiers, by default) lists the files that are not. A key found in two state
files stops every command that reads state with `Locallingo::Error` naming both files; a key in
another namespace's file is moved to its own on the next save.

`lingo translate` keeps each processed locale's state in step with its files: it
prunes the entries of keys that are gone and records a baseline for translated
keys that have none (hand-added ones). An entry it neither prunes nor
retranslates keeps its hashes and `manual` flag. It needs no credentials when there
is nothing to translate, and names every entry (`- de: billing.old_key`), in
`--dry-run` too. `--force-key` runs touch only the named keys, and prune only what
their new shape replaces (a text that became a block or a list). `lingo sync` does
the same and also marks every outdated translation current, naming each.
The opt-in `state_drift` validator fails while state and files disagree. The
source locale keeps no state unless it is also a target: `lingo sync` (without
`--locale`) or `lingo normalize` removes its files, written before 0.8.

A recorded baseline is not `manual`. If an entry was deleted by accident,
restore it from version control before translating; to protect a hand-written
or renamed value, run `lingo accept-edits --key KEY` (it needs
`validators.manual_edits`).

The legacy flag forms (`lingo --translate`, `lingo --validate`, …) still work and
print a one-line deprecation notice, so you can migrate CI and docs incrementally.

## RuboCop cops

```yaml
# .rubocop.yml
require:
  - locallingo/rubocop
inherit_gem:
  locallingo: config/default.yml
```

- **`Locallingo/RelativeI18nKey`** — flags relative `t(".key")` lookups and
  autocorrects them to fully-qualified keys derived from the file path and
  enclosing method. Configure `ScopedDirectories` for your layout.
- **`Locallingo/StrftimeInView`** — flags `.strftime(...)` in views; use
  `I18n.l(value, format: :name)` instead. `value:`-pair inputs (HTML datetime)
  are exempt.

Locallingo recommends disabling Rails' `Rails/I18nLazyLookup` and
`Rails/I18nLocaleTexts`, which fight the fully-qualified-key convention.

## Programmatic use

```ruby
config = Locallingo.configuration(root_path: Dir.pwd)
Locallingo::Manager.new(config:).validate           # => [violations]
Locallingo::Manager.new(config:).sync_state!        # => SyncResult(state:, pruned:, recorded:, marked_current:, removed_files:)
Locallingo::Manager.new(config:).normalize_state!   # => { locale => [rewritten or removed state files] }
Locallingo::QualityChecker.new(config:).check(locale: "en")
```

`QualityChecker#check_texts(texts, locale:, use_ai: false)` runs the same
static checks, terminology, British spellings and optional AI review over a
`{ key => text }` hash instead of the locale files, and returns the same
suggestion hashes. With `use_ai: true` every given key is reviewed (no
sampling). `QualityChecker.new(…, context:)` takes a `RubyLLM::Context` for
the AI pass, as `Translator.new` does:

```ruby
checker = Locallingo::QualityChecker.new(config:, context: RubyLLM.context { |c| c.anthropic_api_key = key })
checker.check_texts(result.translations, locale: "de", use_ai: true)
# => [{ key:, text:, locale:, category:, issue:, match:, severity:, source: :static | :ai }, …]
checker.unreviewed # => {} or { "title" => { "error" => "RubyLLM::OverloadedError" } }
```

`unreviewed` names what the last `check`, `check_key` or `check_texts` with
`use_ai: true` could not review of the keys it sent, so a failed review is not
mistaken for a clean one. `check` sends a sample of up to `quality.sample_size` keys
unless `keys:` is given; keys outside the sample are not listed. The reasons:

- a request that still failed after the retries: the error class
- missing credentials: `Locallingo::MissingCredentialsError` (nothing is raised)
- a reply, or an entry of one, that cannot be used: `JSON::ParserError`
- a value that is not a String: `TypeError` (`nil` is left out)

It belongs to the last call, so give each thread its own checker to read it.

`Locallingo::Configuration.parse(yaml, root_path:, package:)` resolves the same
config from YAML text (ERB included) instead of reading `.locallingo.yml`. A
configuration loaded from the file reads it when it is built, never cached.

### Translating text that is not in locale files

`Locallingo::Translator` runs the same prompt (rules, glossary, language guide),
provider, model and batching over a plain `{ key => text }` hash:

```ruby
require "ruby_llm" # for RubyLLM.context (Bundler.require already loads it in Rails)

translator = Locallingo::Translator.new(
  config: Locallingo.configuration(root_path: Dir.pwd),
  context: RubyLLM.context { |c| c.anthropic_api_key = tenant_key }, # optional, per-tenant key
  pause: 0                                                           # no sleep between batches
)

result = translator.translate(
  { "title" => "Hello", "intro" => "Some **markdown**." },
  from: "en", to: "de",
  style: :prose,                                 # :ui (default) or :prose (keeps Markdown, no brevity rule)
  instructions: "Write in a warm, plain voice."  # appended after the language guide
)
result.translations # => { "title" => "Hallo", "intro" => "Etwas **Markdown**." }
result.failed       # => keys that failed after retries
```

- Every call runs on a `RubyLLM::Context`: the `context:` given, else one
  built for that call from the resolved key. The global `RubyLLM.config` is
  never written, so tenants can translate concurrently.
- `MissingCredentialsError` is raised before any call when no key is found.
- An error no retry can fix is raised unchanged on the first request, and the
  translations of earlier batches in that call are lost:
  `RubyLLM::PaymentRequiredError`, `UnauthorizedError`, `ForbiddenError`,
  `ConfigurationError`, and a `RateLimitError` whose code is
  `insufficient_quota` (a spent OpenAI quota). `QualityChecker#check_texts`
  with `use_ai: true` raises the same errors.
- Any other failed request is retried. When the retries are spent, the key is in
  `failed` and `rejections[key]` is `{ "error" => "<error class>" }`; a value that
  is not text has `JSON::ParserError` there. A reply that
  is not valid JSON splits the batch instead; a single key whose reply still is
  not valid is in `failed` without a reason.
- `translate.max_batch_chars` (or `max_batch_chars:`) limits the source
  characters per batch (a single longer value is sent alone, not split); `translate.pause` (or `pause:`) is the sleep after each
  batch. Retries of failed or omitted keys keep their own backoff.
- `Locallingo::Prompt.translation(config:, from:, to:, style:, instructions:, placeholders:)`
  returns the prompt itself.

Texts with their own token syntax (a template language, an interpolation
format other than `placeholder_style`) pass `placeholders:`, a list of Regexps
(default: `translate.placeholders`, regex strings compiled with `Regexp::MULTILINE`, `[]`). The prompt names the
patterns, and each reply is checked: the tokens every pattern matches in a
value must equal its source's, compared on the exact text and by count (order
may change). A value that differs is re-requested in the omitted-key rounds;
one that still differs is never returned, but listed in `failed` and in
`rejections`:

```ruby
LIQUID = [/\{\{.*?\}\}/m, /\{%.*?%\}/m]

result = translator.translate(texts, from: "en", to: "de", style: :prose, placeholders: LIQUID)
result.translations # only values whose tokens match their source
result.failed       # => ["body"]
result.rejections   # => { "body" => { "missing" => ["{% paragraph %}"], "extra" => [] } }
```

`Locallingo::Placeholders.compare(source, translated, patterns)` is the check
itself (`nil` when the tokens match). `RecordTranslator#call` takes
`placeholders:` too; a record with a rejected segment is not written. The
`lingo` CLI does not use `translate.placeholders`.

`Locallingo::Drift` is the missing / outdated / hand-edited rule over the state
entry shape (`source_hash`, `target_hash`, `manual`), for strings or nested
values:

```ruby
drift = Locallingo::Drift.new  # hasher: any callable(String) -> String
drift.status(source:, target:, entry:)  # => :missing | :outdated | :current
drift.due?(source:, target:, entry:, force: false, include_manual: false)
drift.hand_edited?(target:, entry:)
drift.record(source:, target:, manual: false) # => a new entry
```

### Translating records

`require "locallingo/active_record"` (ActiveRecord >= 7.1; nothing loads
ActiveRecord otherwise) adds a concern for a JSON(B) column keyed by locale
plus a JSON(B) state column:

```ruby
class Article < ApplicationRecord
  include Locallingo::Translatable

  translates_content :body,                  # { "en" => { … }, "de" => { … } }
    state: :translation_state,               # { "de" => { "source_hash", "target_hash", "manual" } }
    source_locale: -> { "en" },              # String/Symbol, or a callable run on the record
    target_locales: -> { %w[de sv] },
    translatable: ->(path, value) { true }   # optional filter on flattened String leaves
end

article.translation_status(:de)   # => :missing | :outdated | :current
article.translation_manual?(:de)
article.translation_due?(:de, force: false)
article.record_translation(:de, manual: false)

Locallingo::RecordTranslator.new(translator:)
  .call(Article.where(id: ids), to: "de", style: :prose)
# => { translated: 3, failed: { article_id => [paths] }, skipped: [ids] }
```

- Saving a record runs `mark_hand_edits`: a target locale a person changed is
  flagged `manual` and never machine-overwritten (`include_manual: true`
  overrides, keeping the flag). That includes a target locale saved for the
  first time, e.g. a source copy used as a placeholder at `create!`: leave
  untranslated locales out of the column instead. A cleared locale is not
  flagged and is due again, unless it was already `manual`: the flag stays, so
  retranslating it needs `include_manual: true`.
- `RecordTranslator` sends one batched translation per source locale across all
  due records, then writes each record under `record.with_lock`. A record whose
  source changed, or whose target became manual, while the model answered is
  skipped (`skipped:`) and left for the next run, as is a due record with no
  translatable text.
- Nested values keep their shape; leaves the `translatable:` filter rejects are
  copied from the source. A record with any segment that failed after retries
  is not written at all: its paths are reported in `failed:`, and it stays due
  for the next run (your fallback to the source locale applies meanwhile).
- Writes use `update_columns`; pass `write: ->(record, attributes) { … }` to
  bump a lock version or run validations.
- `translates_content` freezes the declaration as it is made, at boot: the
  column and state names, a String or Array locale option (as a frozen copy)
  and the drift. Callables are kept as they are, so they may close over app
  state; like the model itself, a declaration is read on the main Ractor.

## License

MIT © Mikael Henriksson
