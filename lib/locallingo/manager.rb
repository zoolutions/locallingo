# frozen_string_literal: true

require "yaml"
require "json"
require "logger"
require "fileutils"

require_relative "configuration"
require_relative "key_flattener"
require_relative "state_store"
require_relative "drift"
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

module Locallingo
  # Manages translations with source-hash change detection.
  #
  # - Tracks source hashes to detect changes (drift)
  # - Only translates missing/changed keys
  # - Validates translation completeness (config-selected validators)
  # - Merges LLM output back into the flat `<namespace>.<locale>.yml` files
  #
  # Everything app-specific (locales, provider/model, prompt context/glossary,
  # per-language guides, which validators run) comes from the Configuration.
  class Manager
    MAX_RETRIES = BatchTranslator::MAX_RETRIES
    MAX_MISSING_RETRIES = BatchTranslator::MAX_MISSING_RETRIES
    BASE_SLEEP_DURATION = BatchTranslator::BASE_SLEEP_DURATION

    # What #sync_state! did: the synced state per locale, and the keys it
    # pruned per locale (sorted; computed, not written, on a dry run).
    SyncResult = Data.define(:state, :pruned)

    # `rejections` holds the last #translate! run's reasons per locale:
    # `{ locale => { key => { "glossary" => [terms] } } }`.
    attr_reader :config, :dry_run, :verbose, :logger, :cli_name, :rejections

    def initialize(config: nil, root_path: nil, package: nil,
                   dry_run: false, verbose: false, logger: nil, cli_name: "lingo")
      @config = config || Configuration.load(root_path: root_path || Dir.pwd, package:)
      @dry_run = dry_run
      @verbose = verbose
      @cli_name = cli_name
      @state = StateStore.new(@config.state_dir)
      @drift = Drift.new
      @provider = Providers::RubyLLM.new(provider: @config.provider)
      @logger = logger || build_logger
      @rejections = {}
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

        violations.concat(missing_validator.call(source:, target:, locale:)) if config.validator_enabled?(:missing)
        if config.validator_enabled?(:outdated)
          violations.concat(outdated_validator.call(source:, locale_state:, locale:))
        end
        if config.validator_enabled?(:manual_edits)
          violations.concat(Validators::ManualEdits.new(cli_name:).call(target:, locale_state:, locale:))
        end
      end

      violations.concat(state_format_violations) if config.validator_enabled?(:state_format)
      violations
    end

    # Translate missing/changed keys for one or all target locales. Returns
    # `{ locale => failed_keys }`; keys that failed are not written.
    #
    # Manual (hand-edited) keys are skipped by `force` and `force_keys`;
    # `include_manual` lets the named `force_keys` overwrite them anyway.
    def translate!(locale: nil, force: false, force_keys: [], include_manual: false)
      @glossary = Glossary.new(config.glossary)
      @provider.ensure_credentials!
      @rejections = {}

      locales_to_process = locale ? [locale] : config.target_locales
      source = load_source_translations
      # Every locale's state is read before the first provider call, so a
      # corrupted or duplicated entry stops the run before anything is written.
      states = locales_to_process.to_h { |target_locale| [target_locale, @state.load(target_locale)] }

      states.to_h do |target_locale, locale_state|
        [target_locale, translate_locale(source, target_locale, locale_state, force:, force_keys:, include_manual:)]
      end
    end

    # Mark hand-edited target values as intentional (source_hash + target_hash +
    # manual flag) so the manual-edits validator stops flagging them and
    # translate won't overwrite them. Unscoped, it accepts exactly the keys the
    # manual-edits validator flags; `keys:` accepts the named keys regardless of
    # drift; `all: true` marks every translated key (initial adoption). Returns
    # `{ locale => accepted_keys }`.
    def accept_edits!(locale: nil, keys: [], all: false)
      source = load_source_translations
      locales = locale ? [locale] : config.target_locales

      plans = locales.map do |target_locale|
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

    # Refresh source hashes from the current translation files, backfill a
    # `target_hash` baseline for entries that lack one, and prune state for
    # keys that no longer exist. An existing `target_hash` and the `manual`
    # flag are never touched — hand-edit protection is never dropped by a
    # sync; use `accept_edits!` to resolve hand-edit drift explicitly.
    # Every locale is computed before any is written, so a state error in one
    # locale writes nothing. Returns a SyncResult.
    def sync_state!
      source = load_source_translations

      en_state = @state.load(config.source_locale)
      source.each { |key, value| en_state[key] = { "source_hash" => @state.hash(value) } }
      state = { config.source_locale => en_state }
      pruned = { config.source_locale => prune!(en_state, source) }

      config.target_locales.each do |locale|
        state[locale], pruned[locale] = sync_locale_state(source, locale)
      end
      state.each { |locale, locale_state| save_state(locale, locale_state) } unless dry_run
      SyncResult.new(state:, pruned:)
    end

    # Rewrite every state file (source and target locales) in canonical form
    # without changing its content. Returns `{ locale => [file basenames] }`,
    # the files rewritten (or, on a dry run, that would be).
    def normalize_state!
      config.all_locales.to_h { |locale| [locale, @state.normalize(locale, dry_run:)] }
    end

    # Run the configured after_translate hook commands (from the app root, in
    # the child process only: the process-wide cwd is never changed).
    def run_after_translate_hooks
      config.after_translate.each do |command|
        log("Running: #{command}")
        system(command, chdir: config.root_path)
      end
    end

    private

    def missing_validator = @missing_validator ||= Validators::Missing.new(cli_name:)
    def outdated_validator = @outdated_validator ||= Validators::Outdated.new(cli_name:)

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
      config.all_locales.flat_map { |locale| validator.call(files: @state.normalize(locale, dry_run: true), locale:) }
    end

    def save_state(locale, locale_state)
      @state.save(locale, locale_state).each do |key, from, to|
        log("  Moved state key #{key} from #{from} to #{to}")
      end
    end

    # Removes the keys of +state+ not in +keep+; returns them, sorted.
    def prune!(state, keep)
      gone = state.keys.reject { |key| keep.key?(key) }.sort
      gone.each { |key| state.delete(key) }
      gone
    end

    def sync_locale_state(source, locale)
      target = load_locale_translations(locale)
      locale_state = @state.load(locale)

      target.each do |key, value|
        next unless source[key]

        existing = locale_state[key]
        entry = existing.is_a?(Hash) ? existing.dup : {}
        entry["source_hash"] = @state.hash(source[key])
        # Backfill a baseline for hand-added translations so the manual-edits
        # validator can watch them; an existing target_hash is never recomputed —
        # that would silently absorb hand-edit drift.
        entry["target_hash"] ||= @state.hash(value)
        locale_state[key] = entry
      end
      [locale_state, prune!(locale_state, target)]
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
      return if missing.empty?

      raise Error, "accept-edits: key(s) not found in any target locale: #{missing.join(", ")}"
    end

    def translate_locale(source, target_locale, locale_state, force:, force_keys:, include_manual:)
      log("Processing #{target_locale}...")
      @rejections[target_locale] = {}

      target = load_locale_translations(target_locale)
      exceptions = load_exceptions(target_locale)

      if force_keys.any? && !force
        force_keys = resolve_force_keys(source, force_keys, locale_state, include_manual:, locale: target_locale)
        # Every named key was manual: translate nothing rather than falling
        # back to the missing/outdated keys nobody asked for.
        if force_keys.empty?
          log("  No keys to translate for #{target_locale} (every --force-key is manual)")
          return []
        end
      end
      keys = determine_keys_to_translate(source, target, locale_state, force:, force_keys:, exceptions:)
      if keys.empty?
        log("  No keys to translate for #{target_locale}")
        return []
      end

      log("  Translating #{keys.size} keys...")
      translated, failed, @rejections[target_locale] =
        batch_translator(target_locale).call(source, keys, instructions: translation_prompt(target_locale))

      successful = translated.except(*failed)
      unless dry_run
        merge_translations(target_locale, successful)
        update_locale_state(source, locale_state, successful)
        save_state(target_locale, locale_state)
      end

      log("  Completed #{target_locale}: #{successful.size} translated, #{failed.size} failed")
      failed
    end

    def translation_prompt(locale) = Prompt.translation(config:, from: config.source_locale, to: locale)

    def determine_keys_to_translate(source, target, locale_state, force:, force_keys:, exceptions:)
      manual_keys = locale_state.select { |_key, entry| @drift.manual?(entry) }.keys.to_set
      return source.keys - manual_keys.to_a if force
      return force_keys & source.keys if force_keys.any?

      excluded = exceptions.keys.to_set | manual_keys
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

    def merge_translations(locale, translations)
      translations.group_by { |key, _| key.split(".").first }.each do |namespace, pairs|
        file_path = find_or_create_locale_file(locale, namespace)
        existing = File.exist?(file_path) ? YAML.load_file(file_path) : {}
        existing[locale] ||= {}
        pairs.each { |key, value| KeyFlattener.set_nested_value(existing[locale], key, value) }
        File.write(file_path, existing.to_yaml)
      end
    end

    def find_or_create_locale_file(locale, namespace)
      pattern = File.join(config.locales_dir, "**", "#{namespace}.#{locale}.yml")
      Dir.glob(pattern).min || File.join(config.locales_dir, "#{namespace}.#{locale}.yml")
    end

    def load_source_translations = load_locale_translations(config.source_locale)

    def load_locale_translations(locale)
      translations = {}
      patterns = [
        File.join(config.locales_dir, "**", "*.#{locale}.yml"),
        File.join(config.locales_dir, "#{locale}.yml")
      ]

      patterns.each do |pattern|
        Dir.glob(pattern).each do |file|
          content = YAML.load_file(file)
          next unless content.is_a?(Hash) && content[locale]

          KeyFlattener.flatten(content[locale]).each do |key, value|
            translations[key] = value if value.is_a?(String)
          end
        end
      end

      translations
    end

    def load_exceptions(locale)
      exception_file = File.join(config.exceptions_dir, "#{locale}.yml")
      return {} unless File.exist?(exception_file)

      content = YAML.load_file(exception_file)
      return {} unless content.is_a?(Hash) && content[locale]

      KeyFlattener.flatten(content[locale])
    rescue StandardError => e
      log("  Failed to load exceptions for #{locale}: #{e.message}", level: :warn)
      {}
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
