# Changelog

All notable changes to this project are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.10.1] - 2026-12-30

### Fixed
- `lingo translate` follows the source when a key changes shape (a text becomes a
  block or a list, or the reverse). It crashed after the model had answered, so the
  translations were lost, or wrote a wrong value (`"One"` became `"Onene"`). The
  target's old value is replaced, and its state entry is pruned and listed in the
  same run, also with `--force-key`. (#59)
- A translation is written to every file that holds the key's old value. With the key in
  `<locale>.yml` or another namespace's file, the new text went to
  `<namespace>.<locale>.yml` and the old one stayed. (#59)
- A list at the top level of a locale is written to one `<namespace>.<locale>.yml`; each
  item went to a file of its own (`steps[0].de.yml`). (#59)
- A target file that is empty or has only comments no longer crashes the run after the
  model has answered. (#59)
- A key YAML does not read as a string (`1:`, `yes:`) is updated in place; the new text
  was added under a second key. (#59)

## [0.10.0] - 2026-12-30

### Added
- `QualityChecker#unreviewed`: what the last `check`, `check_key` or `check_texts`
  with `use_ai: true` could not review, as `{ key => { "error" => "<error class>" } }`.
  `lingo quality --ai` prints how many keys that is and why (on stderr with
  `--json`); its exit code is unchanged. (#56)
- `lingo quality` prints an AI finding's suggested text. (#56)

### Fixed
- A failed AI review no longer reads as "no findings". A transient error is
  retried as in `Translator#translate`; an unparseable reply splits the texts; a
  malformed entry costs only its own key. (#56)
- An AI finding takes only the fields asked for from the reply (`issue`,
  `suggestion`, `severity`), and an unknown severity is `:info`: the CLI counted such a finding
  without printing it. A broken `glossary` raises instead of reading as a failed
  review. (#56)
- A truncated or invalid model reply is an error. An object nested in it, or an
  empty `{}`, was taken for the whole reply. Several objects in one reply are
  merged (only the first was read), unless they disagree on a key or are entries of
  an array. (#56)
- A blank source text is written as it is, never sent: it could fail `lingo translate`
  on every run. (#56)
- A reply value that is not text (an object, a number) or is blank is no longer
  accepted as a translation: the key is requested again, then in `failed`. (#56)
- `lingo translate` names an `after_translate` hook that failed and exits 1; it
  printed "Translation complete!". `Manager#run_after_translate_hooks` returns the
  failed commands. (#56)
- `translate --force-key` raises on a key the source locale does not have, and
  `translate` on an exceptions file it cannot read (it translated the keys the file
  excludes). (#56)
- `quality` and `fix-quality` (`QualityChecker#check`, `#check_key`, `#fix!`) raise
  on a locale that is neither configured nor has translations. `check_texts` warns
  about a value that is not a String. (#56)
- `fix-quality` applies every fix of one text, also fixes `<locale>.yml`, and names
  and counts as skipped a suggestion it could not apply. (#56)

## [0.9.0] - 2026-12-30

### Added
- Ruby 4.1 is supported and tested in CI.

### Fixed
- `Translator#translate` and `QualityChecker#check_texts(use_ai: true)` can now
  raise: a permanent provider error is raised unchanged on the first request. It was
  retried on a timer, then swallowed: the keys were in `failed` without a reason,
  and `check_texts` returned no AI findings. The errors are
  `RubyLLM::PaymentRequiredError`, `RubyLLM::UnauthorizedError`,
  `RubyLLM::ForbiddenError`, `RubyLLM::ConfigurationError`, and a
  `RubyLLM::RateLimitError` whose code is `insufficient_quota`.
  `QualityChecker#check` and `#check_key` with `use_ai: true`,
  `RecordTranslator#call` and `Manager#translate!` raise them too. A stand-in for
  `Providers::RubyLLM`, such as a test fake, must answer `permanent_error?`. (#53)
- `lingo translate` writes the batches translated before such an error, runs the
  hooks (neither under `--dry-run`), lists the keys that had failed by then
  (`Manager#failed`), prints the error once and exits 1; `lingo quality --ai`
  prints it and exits 1. (#53)
- An interrupted `translate` (Ctrl-C) writes the batches it had translated, except
  under `--dry-run`. (#53)
- A key whose request still fails after the retries has its reason in
  `Result#rejections` and `Manager#rejections`: `{ "error" => "<error class>" }`. (#53)

## [0.8.0] - 2026-12-27

### Added
- `lingo translate` keeps each processed locale's state in step with its files,
  also when nothing needs translating: it prunes the entries of keys that are
  gone and records a baseline for translated keys that have none, and names
  both. An entry it neither prunes nor retranslates keeps its hashes and
  `manual` flag, and files with nothing to fix are not written. `--force-key` runs touch only the named keys;
  `--dry-run` lists the changes. `Manager#state_changes` holds them, as
  `Locallingo::StateReconciler` results. (#49)
- The `state_drift` validator (`Validators::StateDrift`) reports entries of keys that
  are gone, translated keys without a complete entry, and state files of the
  source locale. Off by default; it is in both default strict tiers, so
  `validators.state_drift: true` turns it on, and a `strict:` list of your own
  needs it added. (#49)
- `lingo sync` names every outdated translation it marks current (it did so
  silently), every baseline it records and every file it removes, and takes
  `--locale`. (#49)

### Changed
- The source locale keeps no state, unless it is also a target: nothing read
  it. `sync` no longer writes it, `sync` (without `--locale`) and `normalize`
  delete the existing `<namespace>.<source>.json`
  files, `state_format` ignores them, and every command works while they still
  exist. (#49)
- `Manager::SyncResult` has `recorded`, `marked_current` and `removed_files`,
  and its `state` and `pruned` no longer have a key for the source locale. In
  the result of `Manager#normalize_state!`, the key of a source locale that is
  not a target lists the files removed, no longer files rewritten. (#49)
- `translate` needs credentials only when there is a key to translate. (#49)

### Fixed
- `sync` keeps a `manual` entry whose value was removed while the source still
  has the key: without it, the next `translate` filled the value by machine.
  The `missing` message for such a key names the ways out; it said to run
  `translate`, which skips it. (#49)
- `translate`, and `accept-edits` with `manual_edits` on, raise
  `Locallingo::Error` for a source-only locale as `--locale`; `translate` could send the source to be translated into
  itself. `sync --locale` was ignored and synced every locale; it now also raises
  for a locale that is not a target. (#49)

## [0.7.0] - 2026-12-16

### Added
- Glossary targets: a `glossary` value may be a mapping with `meaning` and
  `targets` (`{ locale => term }`). When a source text contains the term (whole
  words, case-insensitive), its translation must contain the target for its
  locale (case-insensitive substring); a value that does not is re-requested,
  then reported as failed and not written, with a `"glossary" => [terms]`
  rejection (`Translator::Result#rejections`, `Manager#rejections`, and
  `lingo translate`'s failure list). The prompt shows the target for the locale
  being translated only. Placeholders, HTML tags, link targets, URLs and email
  addresses are left out of the match, so an enforced term and its targets
  must be plain text (a malformed entry raises `Locallingo::Error`). In the
  translation a placeholder or a line-breaking or block tag separates words, and a target may
  run across any other tag (`Bestell<wbr>position`).
  A String value is a hint, as before.
  `Locallingo::Glossary` is the check. (#46)
- `lingo normalize` (`Manager#normalize_state!`, `StateStore#normalize`)
  rewrites every state file in canonical form without changing its content;
  `--dry-run` lists the files. The new `state_format` validator lists
  non-canonical state files. (#46)
- `lingo sync` (and `--dry-run`) names every state entry it prunes and ends
  with the count. (#46)

### Changed
- `StateStore#save` leaves a file alone when its parsed content is unchanged
  (before, any byte difference rewrote it), so a run no longer re-sorts state files of namespaces it
  did not touch. It returns the keys it moved out of another namespace's file.
  (#46)
- A state key found in two files of one locale raises `Locallingo::Error`
  naming the key and both files; before, the file read last won silently. A key
  in another namespace's file (and no other) moves to its own on the next save,
  logged. A state file that is not a JSON object raises too. (#46)
- `state_format` is on by default and in both default strict tiers, so
  `lingo validate --strict` fails on a state file that is not in canonical
  form: run `lingo normalize` once after upgrading. A `strict:` list of your
  own does not include it until you add it. (#46)
- `Manager#sync_state!` returns a `Manager::SyncResult` (`state`, `pruned`)
  instead of the state Hash; on `--dry-run` its state is what the sync would
  write (it was the state on disk). It computes every locale before writing
  any. (#46)
- A non-String glossary term (a YAML key such as `no:` read as a boolean)
  raises `Locallingo::Error`; quote it. So does a glossary value that is
  neither a String nor a mapping, an empty `term:` included. (#46)

## [0.6.1] - 2026-10-23

### Added
- `Translator#translate(…, placeholders:)` takes a list of Regexps (default:
  the new `translate.placeholders` config key, regex strings, `[]`) for the
  tokens the texts use. The prompt names the patterns, and a value whose
  tokens differ from its source's (exact text, by count) is re-requested in
  the omitted-key rounds, then reported in `failed` instead of returned.
  `Locallingo::Placeholders` is the check. (#43)
- `Translator::Result#rejections` (`{ key => { "missing" => [...], "extra" =>
  [...] } }`) and `BatchTranslator.new(…, accept:)`, whose `call` now returns
  `[translations, failed, rejections]`. `RecordTranslator#call` passes
  `placeholders:` through. The `lingo` CLI is unchanged. (#43)
- `QualityChecker#check_texts(texts, locale:, use_ai: false)` runs the static
  checks, terminology, British spellings and the optional AI review over a
  `{ key => text }` hash instead of the locale files; `QualityChecker.new`
  takes `context:` (a `RubyLLM::Context`) for the AI pass. (#43)

## [0.6.0] - 2026-10-15

### Added
- `Locallingo::Configuration.parse(text, root_path:, package:)` resolves
  config from YAML text (ERB included) instead of `.locallingo.yml`, merged
  over the shipped defaults the same way. (#35)
- Concurrency conformance, development only (no new runtime dependency): CI
  runs the suite on Ruby 4.0 too, and every pull request runs
  conformance-kit 0.4's Conformance workflow: thread and fiber contention
  examples, a Ractor canary of the pure core on Ruby 4.0, and a strict audit
  of the gem's shared state. (#35)

### Changed
- Settings are frozen after boot, with nothing to call: the default settings
  are frozen at load, and `Locallingo.configure` (a Rails initializer, or the
  CLI's `.locallingo.rb`) publishes them frozen, in one assignment, so a
  concurrent reader sees the old settings or the new, never half of them.
  Concurrent `configure` calls run one at a time, so neither drops the
  other's keys. Change them by calling `configure` again: **writing to
  `Locallingo.settings` directly now raises `FrozenError`.** String keys are
  stored as frozen plain String copies (a String subclass or its ivars are not
  kept), so the settings are Ractor-shareable. A callable
  key is kept as it is and never makes `configure` raise, even when it closes
  over app state (a logger, a vault client); it keeps the settings readable
  on the main Ractor only. (#35)
- `translates_content` freezes its declaration at boot: the column and state
  names and a String or Array `source_locale:`/`target_locales:` (as frozen
  copies; the objects passed in are not frozen), and the drift. **Mutating them
  through `locallingo_translatable` now raises `FrozenError`.** Callables
  (`source_locale:`, `target_locales:`, `translatable:`, `hasher:`) are kept
  as they are and never make the declaration raise. (#35)

### Fixed
- Without a `RubyLLM::Context`, a translation or quality-review call no
  longer writes the resolved key into the process-global `RubyLLM.config`;
  each call runs on a context of its own. Two translators with different keys
  in one process could race, and one chat with the other's key. (#35)
- `after_translate` hooks run via `system(command, chdir:)` instead of inside
  `Dir.chdir`, which moved the working directory of the whole process while a
  hook ran. (#35)
- The static quality checks and `Configuration` (its ERB included) run inside
  a non-main Ractor on Ruby 4.0: nested constants are frozen, and ERB no
  longer evaluates on `TOPLEVEL_BINDING` (templates still resolve constants
  from the top level, as the app sees them). (#35)

## [0.5.1] - 2026-10-13

### Added
- `Locallingo::Translator#translate(texts, from:, to:, style:, instructions:)`
  translates a plain `{ key => text }` hash with the configured prompt,
  glossary, language guide, provider and model, and returns `translations` and
  `failed`. (#33)
- `Locallingo::Prompt.translation`: the translation prompt, public. `style:
  :prose` keeps Markdown structure and drops the UI brevity rule;
  `instructions:` is appended after the language guide. The CLI's `:ui`
  prompt is unchanged. (#33)
- `Providers::RubyLLM.new(provider:, context:)` and `Translator.new(context:)`
  take a `RubyLLM::Context`; with one, the global `RubyLLM.config` is never
  written. (#33)
- `translate.max_batch_chars` limits the source characters per batch (a single
  value over the limit is sent alone, never split); `translate.pause` sets the
  sleep after each batch (default `1.0`). (#33)
- `Locallingo::Drift`: missing / outdated / manual / hand-edited decisions as a
  value over the state entry shape, for strings and nested values, with a
  pluggable hasher. `Manager` and the validators use it; behaviour is
  unchanged. (#33)
- `require "locallingo/active_record"` adds `Locallingo::Translatable`
  (`translates_content`), and `Locallingo::RecordTranslator` translates many
  records in one batched call, writing each under its row lock. (#33)

## [0.5.0] - 2026-10-09

### Added
- `lingo quality --prefix yoga.` checks only the keys under a prefix, in both
  the static checks and the AI pass. A prefix that matches nothing exits `1`. (#10, #29)
- `lingo quality --key a.b` (repeatable) checks exactly the named keys, and the
  AI pass reviews every named key without sampling. An unknown key exits `1`;
  `--key` and `--prefix` cannot be combined. (#10, #29)
- `quality.sample_size` (default `100`) sets how many keys `quality --ai`
  samples. (#10, #29)
- `lingo translate --include-manual` lets `--force-key` overwrite keys flagged
  `manual`; each overwritten key is named on stderr and its `manual` flag
  survives. (#11, #30)

### Changed
- `lingo translate --force-key` skips keys flagged `manual` (hand-edited, via
  `accept-edits`) and names each skipped key on stderr, the same protection
  `--force` already gave. If every named key is manual, nothing is translated.
  Pass `--include-manual` to overwrite them as before. (#11, #30)
- The translation prompt asks for natural, idiomatic text in the target
  language ("into natural, idiomatic German") instead of a word-for-word
  translation: the meaning, phrasing and UI conventions a native speaker would
  use, with idioms replaced by their local equivalent. Only newly translated or
  outdated keys are affected; run `lingo translate --force` to redo all
  non-manual keys (hand-edited `manual` keys stay untouched — redo those one at
  a time with `--force-key <key> --include-manual` and compare).
  The source language is now named too (`en` → "English").
- The translation prompt no longer hardcodes "Use formal business language".
  Register (formal "Sie"/"Lei" vs. informal "du"/"tu") belongs in each
  locale's `language_guides` entry; add it there to keep a formal tone.
- `lingo translate` exits `1` when any key fails to translate, and prints
  `⚠️ Translation finished: N keys failed` with the failed keys instead of
  `✅ Translation complete!`. Translated keys are still written and the
  `after_translate` hooks still run; `--dry-run` reports failures but exits `0`.
  Appending `|| true` restores the old always-`0` behaviour, but also hides
  every other failure (missing credentials, a broken config). (#25)
- `Manager#translate!` returns `{ locale => failed_keys }`. (#25)
- Require `ruby_llm` >= 2.1 (constraint is now `>= 2.1, < 3`; host apps pinned
  to RubyLLM 1.x or 2.0 must bump). The translation and quality-review system
  prompts are marked as prompt cache boundaries; the translation prompt is
  reused by every batch of a locale, so providers with prompt caching
  (Anthropic, OpenAI-compatible) bill that repeated prefix at the cached rate. Anthropic only caches prompts
  above its minimum length (~1024 tokens); shorter prompts are sent uncached.

### Fixed
- `lingo quality --ai` includes the locale's `language_guides` entry in the
  review prompt, as `translate` does, so the AI pass can flag violations of the
  guide (e.g. du/Sie register). (#9, #29)
- One invalid value in a model reply (e.g. typographic quotes returned as
  unescaped `"`) no longer fails every key in its batch. A reply that cannot be
  parsed is never resent as-is: the batch is split in half, down to single keys,
  so only the bad key fails. Transport errors still retry with backoff. (#25)
- When a ```json fence holds invalid JSON, the parse error now names the line
  and column inside the fence instead of the fence at line 1. (#25)
- The translation prompt asks the model to escape `"` inside values as `\"`
  and keep typographic quotes (“ ” „ ‚ « ») as they appear in the source. (#25)
- The `duplicate_values` validator reports findings under the configured
  `source_locale` instead of a hard-coded `en`. (#15)

## [0.4.3] - 2026-08-23

### Changed
- Allow `ruby_llm` 2.x (dependency constraint widened from `< 2` to `< 3`). The
  gem only uses RubyLLM's stable chat API and guarded config accessors, so a
  host app can take the RubyLLM 2.0 bump without waiting on Locallingo.

## [0.4.2] - 2026-08-18

### Fixed
- State files are written with a trailing final newline, so the output is
  POSIX-conformant and files that already end with a newline are no longer
  rewritten with newline-only diffs. One-time effect after upgrading: each
  state file gets a single newline-adding rewrite, then stabilizes. (#7)

## [0.4.1] - 2026-07-16

### Fixed
- `lingo sync` backfills a missing `target_hash` from the current target value,
  so hand-added translations (written straight into the YAML, never passing
  through `translate` or `accept-edits`) get a baseline and the `manual_edits`
  validator can watch them. An existing `target_hash` is still never
  recomputed — that would silently absorb hand-edit drift.

## [0.4.0] - 2026-07-16

### Changed
- Unscoped `lingo accept-edits` now accepts only the keys the `manual_edits`
  validator flags (actually hand-edited), instead of stamping `manual: true` on
  every key of the locale. Use the new `--key KEY` (repeatable) for surgical
  accepts, or `--all` for the old blanket behavior (initial adoption).
- Validator suggestions are scoped and safe to follow verbatim: `manual_edit`
  violations suggest `accept-edits --locale <l> --key <key>`, and `outdated`
  violations on manual keys tell you to update the value by hand and re-accept
  it rather than force-translating over curated text.

### Fixed
- `lingo sync` no longer destroys hand-edit protection: it now only refreshes
  each entry's `source_hash` and preserves `target_hash` and `manual: true`
  (the pre-extraction `bin/translate` behavior). Previously a single sync wiped
  both fields for every key, blinding the `manual_edits` validator and causing
  `manual` flags to flip back and forth across branches.
- `translate --force-key` on a `manual`-flagged key keeps the flag. The value is
  still retranslated on explicit request, but no command removes `manual: true`
  anymore — unprotecting a key requires editing the state JSON by hand.
- State files whose content is unchanged are no longer rewritten, so operations
  never touch `.i18n-state/` files for unrelated namespaces.

## [0.3.0] - 2026-07-15

### Added
- `Locallingo.configure { |c| c.anthropic_api_key = ... }` — gem-level provider
  credentials as Strings or lazy callables, for apps whose keys don't live in
  ENV (Rails credentials, app config objects, vaults). Precedence:
  `Locallingo.configure` → host `RubyLLM.configure` → ENV.
- `.locallingo.rb` setup file: the CLI loads it from the project root before
  dispatch, so standalone `lingo` runs can configure credentials without
  booting Rails.

## [0.2.2] - 2026-07-13

### Fixed
- `lingo translate` and `lingo quality --ai` read the provider API key from
  ENV (e.g. `ANTHROPIC_API_KEY`) when RubyLLM has none configured; a key
  configured by the host app still wins. (#2)

## [0.2.1] - 2026-07-07

No gem changes (documentation site only).

## [0.2.0] - 2026-07-07

### Added
- Initial extraction from the `bin/translate` toolchain into a standalone gem.
- `lingo` CLI with subcommands: `status`, `translate`, `validate`, `quality`,
  `fix-quality`, `accept-edits`, `hash`, `sync`. Legacy `--flag` forms still work
  and print a deprecation notice.
- `Locallingo::Configuration` — `.locallingo.yml` with a `defaults:` block plus
  optional per-`packages:` overrides (deep-merged, ERB-evaluated).
- Provider-agnostic translation via RubyLLM (`provider:`/`model:` config).
- Validators (config-gated): `missing`, `outdated`, `duplicate_values`,
  `manual_edits`.
- Quality checks: static rules, universal fixes, configurable terminology lists
  (`business`/`banking`/custom), optional British-spelling drift, plus an
  optional AI review pass.
- Source-hash drift detection with per-namespace state files under `.i18n-state/`.
- Configurable `after_translate` hook commands (e.g. `i18n-tasks normalize -p`,
  `rails i18n:export`).
- RuboCop cops `Locallingo/RelativeI18nKey` (with autocorrect) and
  `Locallingo/StrftimeInView`, loaded via `require: locallingo/rubocop`.
