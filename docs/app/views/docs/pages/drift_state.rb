# frozen_string_literal: true

# How source-hash state powers drift detection and manual-edit protection.
class Views::Docs::Pages::DriftState < DocsUI::Page
  title "Drift & state"
  eyebrow "Validation & quality"

  def lead = "Per-key source hashes are how locallingo knows what changed — and what's safe to skip."

  def content
    the_idea
    the_files
    outdated
    manual_edits
    flag_permanence
    keeping_in_step
    lost_flags
    syncing
  end

  private

  def the_idea
    DocsUI::Section("The idea") do
      md <<~'MD'
        Re-translating everything on every run is slow and expensive. locallingo
        instead records a small hash of the English value each key was translated
        from. On the next run it re-hashes the current source: if the hash still
        matches, the translation is up to date and is skipped; if it differs, the
        source text changed and the translation is *outdated*.

        The result is that `translate` only touches keys that are genuinely
        missing or changed, and `validate` can tell you exactly which translations
        drifted.
      MD
    end
  end

  def the_files
    DocsUI::Section("The state files") do
      md <<~'MD'
        State lives under `state_dir` (default `.i18n-state/`), split into one JSON
        file per top-level namespace and locale — `accounts.de.json`,
        `admin.sv.json` — so diffs stay small and reviewable. Commit them: they're
        how CI and your teammates share the same view of what's current. Only
        target locales have state: the source locale has none unless it is also
        listed as a target.
      MD
      DocsUI::Code(<<~'JSON', filename: ".i18n-state/accounts.de.json")
        {
          "accounts.show.title": { "source_hash": "3f2a9c11", "target_hash": "9b0d44e7" }
        }
      JSON
    end
  end

  def outdated
    DocsUI::Section("Detecting drift") do
      md <<~'MD'
        When you edit an English string, its hash changes. The next
        `lingo validate` compares the stored `source_hash` against the current
        value and reports the key as `outdated` for every target locale — so a
        source edit can't silently leave stale translations behind.
      MD
    end
  end

  def manual_edits
    DocsUI::Section("Protecting manual edits") do
      md <<~'MD'
        State entries also carry a `target_hash`, and a `manual` flag once a value
        is accepted. With `validators.manual_edits` enabled, if someone hand-tunes
        a translation, its target hash no longer matches and `validate` flags a
        `manual_edit`.
        Running `lingo accept-edits` stamps the flagged values as intentional
        (setting `manual: true`) — add `--key a.b.c` to accept one key surgically.
        Protected keys are skipped by `translate`, `--force` and `--force-key`;
        only `--force-key` with `--include-manual` rewrites one, and even then
        the `manual` flag survives.
      MD
    end
  end

  def flag_permanence
    DocsUI::Section("The flag is permanent") do
      md <<~'MD'
        While a key exists, no command removes its `manual: true` — not `sync`,
        not `translate`, not `--force-key`. The only way to unprotect it is to
        delete the flag from its `.i18n-state/` entry by hand. The entry even
        outlives its value: remove the value but keep the source key, and the
        entry stays, so `translate` does not fill it by machine and `validate`
        reports it as `missing` with the ways out.
      MD
    end
  end

  def keeping_in_step
    DocsUI::Section("State follows the files") do
      md <<~'MD'
        Each `lingo translate` brings the state of the locales it processes in
        step with their files, even when no key needs translating:

        - it **prunes** the entry of a key that is gone from the locale's files;
        - it **records** a baseline (`source_hash` and `target_hash`) for a
          translated key that has none, such as one added to the YAML by hand, so
          later source changes and hand edits are seen.

        An entry it does not retranslate keeps its hashes and `manual` flag, so a
        hand-edited or still outdated translation stays visible, and a namespace with nothing to
        fix keeps its files byte for byte. The `state_drift` validator reports
        what `translate` would prune or record.

        | Run | Prunes and records |
        | --- | --- |
        | `translate`, `translate --force` | every target locale |
        | `translate --locale de` | `de` |
        | `translate --force-key KEY` | only the entry of a value that a named key's new shape replaces |
        | `translate --dry-run` | nothing: it lists what it would change |
      MD
    end
  end

  def lost_flags
    DocsUI::Section("When an entry is lost") do
      md <<~'MD'
        The `manual` flag lives only in the entry. Once an entry is deleted,
        nothing tells that its value was hand-written, so the baseline
        `translate` records for it is a plain one: the next source change marks
        it outdated and `translate` overwrites it. That is why `translate` and
        `sync` list every entry they record or prune, and mark pruned manual
        ones `(manual)`.

        - **Entry deleted by accident** (a bad merge): restore it from version
          control before running `translate`.
        - **Key renamed:** rename its entry too, or run
          `lingo accept-edits --key <new key>` afterwards. A rename shows as one
          pruned and one recorded key.
        - **Hand-written value added:** `lingo accept-edits --key <key>`.

        `accept-edits` needs the `manual_edits` validator enabled.
      MD
    end
  end

  def syncing
    DocsUI::Section("Accepting a source edit") do
      md <<~'MD'
        A typo fix in a source string marks every tracked translation of it outdated,
        though none needs translating again. `lingo sync` prunes and records
        like `translate`, then refreshes the `source_hash` of **every** outdated
        translation, so it reads as current. It names each one: a name you did
        not expect is a translation that is really outdated. `--dry-run` lists
        them first. It never rewrites an existing `target_hash` or any `manual`
        flag — hand-edit drift stays visible until you resolve it with
        `accept-edits`.
      MD
      DocsUI::Callout(:note) do
        plain "Run "
        code { "lingo sync" }
        plain " once when you first add locallingo to an app with existing "
        plain "translations: until a key has a state entry, a source change "
        plain "does not mark it outdated."
      end
    end
  end
end
