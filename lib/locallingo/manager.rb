# frozen_string_literal: true

require "yaml"
require "json"
require "logger"
require "fileutils"

require_relative "configuration"
require_relative "key_flattener"
require_relative "state_store"
require_relative "drift"
require_relative "state_reconciler"
require_relative "locale_writer"
require_relative "providers/ruby_llm"
require_relative "batch_translator"
require_relative "prompt"
require_relative "glossary"
require_relative "acceptance"
require_relative "validators/missing"
require_relative "validators/outdated"
require_relative "validators/duplicate_values"
require_relative "validators/manual_edits"
require_relative "validators/state_format"
require_relative "validators/state_drift"

module Locallingo
  # Manages translations with source-hash change detection.
  #
  # - Tracks source hashes to detect changes (drift)
  # - Only translates missing/changed keys
  # - Validates translation completeness (config-selected validators)
  # - Merges LLM output back into the locale files (see LocaleWriter)
  #
  # Everything app-specific (locales, provider/model, prompt context/glossary,
  # per-language guides, which validators run) comes from the Configuration.
  class Manager
    MAX_RETRIES = BatchTranslator::MAX_RETRIES
    MAX_MISSING_RETRIES = BatchTranslator::MAX_MISSING_RETRIES
    BASE_SLEEP_DURATION = BatchTranslator::BASE_SLEEP_DURATION

    # What #sync_state! did (computed, not written, on a dry run). Per target
    # locale: the synced `state`, and the sorted keys whose entry was `pruned`,
    # `recorded` (it had none, or half of one) or `marked_current` (it was
    # outdated). `removed_files` lists the source locale's state files.
    SyncResult = Data.define(:state, :pruned, :recorded, :marked_current, :removed_files)

    # One locale's part of a #translate! run. `changes` is nil when the run
    # does not reconcile state (named force_keys).
    Plan = Data.define(:locale, :state, :changes, :keys)
    private_constant :Plan

    # `rejections` holds the last #translate! run's reasons per locale:
    # `{ locale => { key => { "glossary" => [terms] } } }`, or
    # `{ "error" => class }` when the key's request failed. `state_changes`
    # holds what the last #translate! or #sync_state! pruned and recorded:
    # `{ locale => StateReconciler::Result }`. `failed` holds what the last
    # #translate! returned or, when it raised, the keys that had failed by then.
    attr_reader :config, :dry_run, :verbose, :logger, :cli_name, :rejections, :state_changes, :failed

    def initialize(config: nil, root_path: nil, package: nil,
                   dry_run: false, verbose: false, logger: nil, cli_name: "lingo")
      @config = config || Configuration.load(root_path: root_path || Dir.pwd, package:)
      @dry_run = dry_run
      @verbose = verbose
      @cli_name = cli_name
      @state = StateStore.new(@config.state_dir)
      @drift = Drift.new
      @reconciler = StateReconciler.new(drift: @drift)
      @provider = Providers::RubyLLM.new(provider: @config.provider)
      @logger = logger || build_logger
      @rejections = {}
      @state_changes = {}
      @failed = {}
    end

    # Current translation status per target locale.
    def status
      source = load_source_translations

      config.target_locales.each_with_object({}) do |locale, results|
        target = load_locale_translations(locale)
        locale_state = @state.load(locale)
        missing = source.keys - target.keys
        outdated = outdated_validator.outdated_keys(source, locale_state)

        results[locale] = {
          total_keys: source.keys.size,
          translated: target.keys.size,
          missing: missing.size,
          outdated: outdated.size,
          missing_keys: missing.first(10),
          outdated_keys: outdated.first(10)
        }
      end
    end

    # Validate translations; returns an array of violation hashes. Which checks
    # run is config-driven.
    def validate
      violations = []
      source = load_source_translations

      if config.validator_enabled?(:duplicate_values)
        violations.concat(Validators::DuplicateValues.new.call(source:, locale: config.source_locale))
      end

      config.target_locales.each do |locale|
        target = load_locale_translations(locale)
        locale_state = @state.load(locale)

        if config.validator_enabled?(:missing)
          violations.concat(missing_validator.call(source:, target:, locale:, locale_state:))
        end
        if config.validator_enabled?(:outdated)
          violations.concat(outdated_validator.call(source:, locale_state:, locale:))
        end
        if config.validator_enabled?(:manual_edits)
          violations.concat(Validators::ManualEdits.new(cli_name:).call(target:, locale_state:, locale:))
        end
        if config.validator_enabled?(:state_drift)
          violations.concat(state_drift_validator.call(source:, target:, locale_state:, locale:))
        end
      end

      violations.concat(state_format_violations) if config.validator_enabled?(:state_format)
      violations.concat(source_state_violations) if config.validator_enabled?(:state_drift)
      violations
    end

    # Translate missing/changed keys for one or all target locales. Returns
    # `{ locale => failed_keys }`; keys that failed are not written.
    #
    # Manual (hand-edited) keys are skipped by `force` and `force_keys`;
    # `include_manual` lets the named `force_keys` overwrite them anyway.
    #
    # Each processed locale's state is also brought in step with its files (see
    # StateReconciler), whether or not a key needs translating; #state_changes
    # names what changed. A run with `force_keys` touches only the named keys.
    # The source decides the shape: a target text where the source now has a
    # block or a list (or the reverse) is replaced, and its entry pruned.
    # Provider credentials are needed only when there is a key to translate.
    # A permanent provider error (spent quota, refused key) is raised after the
    # keys translated before it, and their state, are written. A `force_keys`
    # key the source locale does not have, or an exceptions file that cannot be
    # read, raises before anything is translated.
    def translate!(locale: nil, force: false, force_keys: [], include_manual: false)
      @glossary = Glossary.new(config.glossary)
      @rejections = {}
      @state_changes = {}
      @failed = {}

      source = load_source_translations
      ensure_force_keys_exist!(source, force_keys) unless force
      # Every locale's state is read before the first provider call, so a
      # corrupted or duplicated entry stops the run before anything is written.
      plans = locales_to_process(locale).map do |target_locale|
        plan_locale(source, target_locale, force:, force_keys:, include_manual:)
      end
      @provider.ensure_credentials! if plans.any? { |plan| plan.keys.any? }

      plans.each { |plan| translate_locale(source, plan) }
      @failed
    end

    # Mark hand-edited target values as intentional (source_hash + target_hash +
    # manual flag) so the manual-edits validator stops flagging them and
    # translate won't overwrite them. Unscoped, it accepts exactly the keys the
    # manual-edits validator flags; `keys:` accepts the named keys regardless of
    # drift; `all: true` marks every translated key (initial adoption). Returns
    # `{ locale => accepted_keys }`.
    def accept_edits!(locale: nil, keys: [], all: false)
      source = load_source_translations

      plans = locales_to_process(locale).map do |target_locale|
        target = load_locale_translations(target_locale)
        locale_state = @state.load(target_locale)
        accepted = keys_to_accept(source, target, locale_state, keys:, all:)
        [target_locale, target, locale_state, accepted]
      end

      ensure_keys_matched!(keys, plans)

      plans.each_with_object({}) do |(target_locale, target, locale_state, accepted), results|
        accepted.each do |key|
          locale_state[key] = @drift.record(source: source[key], target: target[key], manual: true)
        end
        save_state(target_locale, locale_state) unless dry_run
        results[target_locale] = accepted
      end
    end

    # CRC32 hash of the current source translations (change-detection fingerprint).
    def source_hash
      format("%08x", Zlib.crc32(load_source_translations.to_json))
    end

    # Accept the current source texts: bring state in step with the files, as
    # #translate! does, and mark every outdated translation current by
    # refreshing its `source_hash`. For source edits that need no new
    # translation; the result names each key it marked.
    # An existing `target_hash` and the `manual` flag are never touched —
    # hand-edit protection is never dropped by a sync; use `accept_edits!` to
    # resolve hand-edit drift explicitly. State files of the source locale,
    # which keeps no state, are removed.
    # Every locale is computed before any is written, so a state error in one
    # locale writes nothing. `locale:` limits the run to one target locale and
    # leaves the source locale's files. Returns a SyncResult.
    def sync_state!(locale: nil)
      source = load_source_translations
      marked_current = {}

      @state_changes = locales_to_process(locale, configured: true).to_h do |target_locale|
        target = load_locale_translations(target_locale)
        changes = @reconciler.call(source:, target:, state: @state.load(target_locale))
        marked_current[target_locale] = mark_current!(changes.state, source, target)
        [target_locale, changes]
      end
      state = @state_changes.transform_values(&:state)
      state.each { |target_locale, locale_state| save_state(target_locale, locale_state) } unless dry_run

      SyncResult.new(state:, marked_current:, removed_files: locale ? [] : remove_source_state,
                     pruned: @state_changes.transform_values(&:pruned),
                     recorded: @state_changes.transform_values(&:recorded))
    end

    # Rewrite every target locale's state files in canonical form without
    # changing their content, and remove the source locale's, which keeps no
    # state. Returns `{ locale => [file basenames] }`, the files rewritten or
    # removed (or, on a dry run, that would be).
    def normalize_state!
      files = config.target_locales.to_h { |locale| [locale, @state.normalize(locale, dry_run:)] }
      { config.source_locale => remove_source_state }.merge(files)
    end

    # Run the configured after_translate hook commands (from the app root, in
    # the child process only: the process-wide cwd is never changed). A failing
    # one does not stop the next. Returns the commands that failed.
    def run_after_translate_hooks
      config.after_translate.reject do |command|
        log("Running: #{command}")
        system(command, chdir: config.root_path)
      end
    end

    private

    def missing_validator = @missing_validator ||= Validators::Missing.new(cli_name:)
    def outdated_validator = @outdated_validator ||= Validators::Outdated.new(cli_name:)

    def state_drift_validator
      Validators::StateDrift.new(cli_name:, accept_edits: config.validator_enabled?(:manual_edits))
    end

    # One per locale: `accept` enforces that locale's glossary targets.
    def batch_translator(locale)
      BatchTranslator.new(
        provider: @provider, model: config.translate_model, batch_size: config.batch_size,
        max_batch_chars: config.max_batch_chars, pause: config.pause, log: method(:log),
        accept: Acceptance.build(patterns: [], glossary: @glossary || Glossary.new(config.glossary), locale:)
      )
    end

    def state_format_violations
      validator = Validators::StateFormat.new(cli_name:)
      config.target_locales.flat_map { |to| validator.call(files: @state.normalize(to, dry_run: true), locale: to) }
    end

    def source_state_violations
      state_drift_validator.source_files(files: source_state_files, locale: config.source_locale)
    end

    # State files left from when the source locale's state was written. A source
    # locale that is also a target keeps its files.
    def source_state_files
      config.source_only?(config.source_locale) ? @state.files(config.source_locale) : []
    end

    def remove_source_state
      files = source_state_files
      @state.remove(config.source_locale) if files.any? && !dry_run
      files
    end

    # `configured:` refuses a locale that is not a target: its files load empty,
    # so a sync would prune all of its state.
    def locales_to_process(locale, configured: false)
      return config.target_locales unless locale
      raise Error, "#{locale} is the source locale; name a target locale instead" if config.source_only?(locale)
      raise Error, "#{locale} is not one of the configured target_locales" if configured && !config.target?(locale)

      [locale]
    end

    def save_state(locale, locale_state)
      @state.save(locale, locale_state).each do |key, from, to|
        log("  Moved state key #{key} from #{from} to #{to}")
      end
    end

    # Refreshes the source_hash of +state+'s outdated translations; returns
    # their keys, sorted. An entry without a translation has none to accept.
    def mark_current!(state, source, target)
      keys = outdated_validator.outdated_keys(source, state).select { |key| target.key?(key) }.sort
      keys.each { |key| state[key] = state[key].merge("source_hash" => @state.hash(source[key])) }
    end

    def keys_to_accept(source, target, locale_state, keys:, all:)
      return keys.select { |key| source.key?(key) && target.key?(key) } if keys.any?
      return target.keys.select { |key| source.key?(key) } if all

      target.keys.select do |key|
        source.key?(key) && @drift.hand_edited?(target: target[key], entry: locale_state[key])
      end
    end

    def ensure_keys_matched!(keys, plans)
      return if keys.empty?

      matched = plans.flat_map { |_, _, _, accepted| accepted }
      missing = keys - matched
      raise Error, "accept-edits: key(s) not found in any target locale: #{missing.join(", ")}" if missing.any?
    end

    def ensure_force_keys_exist!(source, force_keys)
      unknown = force_keys - source.keys
      raise Error, "translate: key(s) not found in #{config.source_locale}: #{unknown.join(", ")}" if unknown.any?
    end

    # What to translate for +locale+, and its state brought in step with its
    # files. Reads only: nothing is written before every locale has a plan.
    def plan_locale(source, locale, force:, force_keys:, include_manual:)
      locale_state = @state.load(locale)
      # Also read for named force_keys, which need no target here: a file that
      # cannot be read must raise before the provider call, not at the write.
      target = load_locale_translations(locale)
      if force_keys.any? && !force
        # Every named key may be manual: then translate nothing rather than
        # falling back to the missing/outdated keys nobody asked for.
        keys = resolve_force_keys(source, force_keys, locale_state, include_manual:, locale:).uniq
        return Plan.new(locale:, state: locale_state, changes: nil, keys:)
      end

      changes = @reconciler.call(source:, target:, state: locale_state)
      keys = determine_keys_to_translate(source, target, changes.state, locale:, force:)
      Plan.new(locale:, state: changes.state, changes:, keys:)
    end

    def translate_locale(source, plan)
      log("Processing #{plan.locale}...")
      translator = batch_translator(plan.locale)
      translate_keys(source, plan, translator)
    ensure
      # Also when an error or an interrupt stops the run: these are paid for.
      if translator
        @failed[plan.locale] = translator.failed
        @rejections[plan.locale] = translator.rejections
        write_locale(source, plan, translator.translations)
      end
    end

    def write_locale(source, plan, successful)
      replaced = LocaleWriter.new(locales_dir: config.locales_dir, locale: plan.locale).call(successful, dry_run:)
      changes = reconciled_changes(plan, successful.keys, replaced)
      if changes
        @state_changes[plan.locale] = changes
        log("  State: #{changes.pruned.size} entries pruned, #{changes.recorded.size} recorded") if changes.changed?
      end
      return if dry_run || (successful.empty? && !changes&.changed?)

      update_locale_state(source, plan.state, successful)
      save_state(plan.locale, plan.state)
    end

    # What this run changes in the state besides the entries of the keys it
    # +translated+: those have a new entry, so they were not pruned or recorded.
    # The entries of the +replaced+ texts, which had one until the source's new
    # shape was written, are pruned here. Nil when a run with named force_keys,
    # which does not reconcile, replaced none.
    def reconciled_changes(plan, translated, replaced)
      changes = plan.changes&.except(translated)
      entries = plan.state.slice(*replaced)
      return changes if entries.empty?

      entries.each_key { |key| plan.state.delete(key) }
      changes ||= StateReconciler::Result.new(state: plan.state, pruned: [], pruned_manual: [], recorded: [])
      changes.with(pruned: (changes.pruned + entries.keys).sort,
                   pruned_manual: (changes.pruned_manual + entries.select { |_, e| @drift.manual?(e) }.keys).sort)
    end

    # The translator holds the translations and the keys that failed.
    def translate_keys(source, plan, translator)
      return log("  No keys to translate for #{plan.locale}") if plan.keys.empty?

      log("  Translating #{plan.keys.size} keys...")
      translated, failed = translator.call(source, plan.keys, instructions: translation_prompt(plan.locale))
      log("  Completed #{plan.locale}: #{translated.size} translated, #{failed.size} failed")
    end

    def translation_prompt(locale) = Prompt.translation(config:, from: config.source_locale, to: locale)

    def determine_keys_to_translate(source, target, locale_state, locale:, force:)
      manual_keys = locale_state.select { |_key, entry| @drift.manual?(entry) }.keys.to_set
      return source.keys - manual_keys.to_a if force

      excluded = load_exceptions(locale).keys.to_set | manual_keys
      missing = source.keys - target.keys - excluded.to_a
      outdated = outdated_validator.outdated_keys(source, locale_state) - excluded.to_a
      (missing + outdated).uniq
    end

    # Drops manual keys from the named force_keys (with a loud warning) unless
    # the caller opted in to overwriting them.
    def resolve_force_keys(source, force_keys, locale_state, include_manual:, locale:)
      manual = (force_keys & source.keys).select { |key| @drift.manual?(locale_state[key]) }
      return force_keys if manual.empty?

      if include_manual
        warn_manual_keys(manual, locale, dry_run ? "would overwrite" : "overwriting")
        force_keys
      else
        warn_manual_keys(manual, locale, dry_run ? "would skip" : "skipping", hint: true)
        force_keys - manual
      end
    end

    def warn_manual_keys(keys, locale, verb, hint: false)
      keys.each { |key| warn("#{verb} manual (hand-edited) key #{key} for #{locale}") }
      warn("Pass --include-manual to overwrite manual keys named via --force-key.") if hint
    end

    def update_locale_state(source, locale_state, translations)
      translations.each_key do |key|
        next unless source[key]

        # A force-keyed retranslation overwrites a manual value only with
        # include_manual, and even then the protection flag must survive.
        locale_state[key] = @drift.record(
          source: source[key], target: translations[key], manual: @drift.manual?(locale_state[key])
        )
      end
    end

    def load_source_translations = load_locale_translations(config.source_locale)

    def load_locale_translations(locale)
      translations = {}
      Dir.glob(["**/*.#{locale}.yml", "#{locale}.yml"], base: config.locales_dir).each do |file|
        content = YAML.load_file(File.join(config.locales_dir, file))
        next unless content.is_a?(Hash) && content[locale]

        KeyFlattener.flatten(content[locale]).each do |key, value|
          translations[key] = value if value.is_a?(String)
        end
      end

      translations
    end

    def load_exceptions(locale)
      exception_file = File.join(config.exceptions_dir, "#{locale}.yml")
      content = YAML.load_file(exception_file)
      content.is_a?(Hash) && content[locale] ? KeyFlattener.flatten(content[locale]) : {}
    rescue Errno::ENOENT
      {}
    rescue StandardError => e
      # Ignoring the file would translate the very keys it excludes.
      raise Error, "Cannot read the exceptions file #{exception_file}: #{e.message}"
    end

    def build_logger
      FileUtils.mkdir_p(config.state_dir)
      logger = Logger.new(config.log_file, 5, 1_048_576)
      logger.formatter = proc do |severity, datetime, _progname, msg|
        "[#{datetime.strftime("%Y-%m-%d %H:%M:%S")}] #{severity}: #{msg}\n"
      end
      logger
    end

    def log(message, level: :info)
      logger&.public_send(level, message)
      warn(message) if verbose
    end
  end
end
