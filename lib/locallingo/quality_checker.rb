# frozen_string_literal: true

require "yaml"

require_relative "configuration"
require_relative "key_flattener"
require_relative "providers/ruby_llm"
require_relative "quality/static_rules"
require_relative "quality/british_spellings"
require_relative "quality/terminology"
require_relative "quality/ai_review"

module Locallingo
  # Checks translation quality and suggests improvements.
  #
  # Static (provider-free) checks: regex rules, universal fixes, terminology,
  # optional British-spelling drift, and a very-long-text heuristic. An optional
  # AI pass (RubyLLM) reviews a sample for clarity/professionalism.
  #
  # `check` and `check_key` read the locale files; `check_texts` runs the same
  # checks over a `{ key => text }` hash held anywhere else.
  #
  # `fix!` rewrites the auto-fixable suggestions (universal fixes + British
  # spellings) back into the locale files, preserving case.
  class QualityChecker
    LONG_TEXT_THRESHOLD = 200

    # What the last #check, #check_key or #check_texts with `use_ai: true` could
    # not review: `{ key => { "error" => "<error class>" } }`, in the shape of
    # Translator's `rejections`. Empty after a complete review and after a run
    # without the AI pass. Calls that share a checker across threads share this
    # too (the last one to finish wins): give each its own checker to read it.
    attr_reader :config, :verbose, :logger, :unreviewed

    # +context+ is an optional RubyLLM::Context the AI pass runs on (e.g. a
    # per-call key), as for Translator.
    def initialize(config: nil, root_path: nil, package: nil, verbose: false, logger: nil, context: nil)
      @config = config || Configuration.load(root_path: root_path || Dir.pwd, package:)
      @verbose = verbose
      @logger = logger
      @provider = Providers::RubyLLM.new(provider: @config.provider, context:)
      @unreviewed = {}.freeze
      @terminology = Quality::Terminology.new(@config.terminology_setting, base_path: @config.base_path)
    end

    # Check the translations for a locale: all of them, those under +prefix+
    # (e.g. "yoga."), or exactly the named +keys+. The AI pass reviews a sample
    # of up to `quality.sample_size` keys, or every named key; #unreviewed names
    # those of them it could not review.
    def check(locale: nil, use_ai: false, prefix: nil, keys: nil)
      @unreviewed = {}.freeze
      locale ||= config.source_locale
      translations = scoped_translations(locale, prefix:, keys:)
      return check_texts(translations, locale:, use_ai:) if keys || !use_ai

      check_texts(translations, locale:).concat(ai_sample(translations, locale))
    end

    # Check a single key.
    def check_key(key, locale, use_ai: false)
      @unreviewed = {}.freeze
      text = load_locale_translations(locale)[key]
      return [{ key:, error: "Key not found" }] unless text

      check_texts({ key => text }, locale:, use_ai:)
    end

    # Check a `{ key => text }` hash without reading any file: the static
    # checks on every pair, then, with +use_ai+, the AI pass over every given
    # key (unsampled). Returns the suggestion hashes `check` returns. The AI
    # pass raises a permanent provider error (see #suggest_improvements). A
    # value that is neither nil nor a String is not checked, which is a warning;
    # with +use_ai+ it is in #unreviewed too.
    def check_texts(texts, locale:, use_ai: false)
      @unreviewed = {}.freeze
      texts = stringify_keys(texts).compact
      strings = texts.select { |_key, text| text.is_a?(String) }
      suggestions = strings.flat_map { |key, text| check_text(key, text, locale) }
      return suggestions.concat(suggest_improvements(texts, locale)) if use_ai

      (texts.keys - strings.keys).each { |key| warn "⚠️  Not checked: #{key} is not a String" }
      @unreviewed = {}.freeze # again: a call on another thread may have finished meanwhile
      suggestions
    end

    # Auto-fix the fixable suggestions in the locale files. Returns
    # { fixed: <file count>, skipped: <suggestions not fixed> }: the non-fixable
    # ones, and those whose text is not in a file as it reads (e.g. folded over
    # two lines), which are named in a warning.
    def fix!(locale: nil, dry_run: false)
      locale ||= config.source_locale
      suggestions = check(locale:)
      fixable = suggestions.select { |s| s[:fix] }
      return { fixed: 0, skipped: suggestions.size - fixable.size } if fixable.empty?

      changed, unapplied = apply_fixes(locale, fixable)
      warn_unapplied(unapplied)

      changed.each { |file, content| File.write(file, content) } unless dry_run
      changed.each_key { |file| log("#{dry_run ? "Would fix" : "Fixed"}: #{file}") }

      { fixed: changed.size, skipped: suggestions.size - fixable.size + unapplied.size }
    end

    # AI suggestions for a batch of key=>text pairs. Raises a permanent provider
    # error (spent quota, refused key). Any other error is retried; what still
    # could not be reviewed is a warning and in #unreviewed.
    def suggest_improvements(keys_with_text, locale)
      @unreviewed = {}.freeze
      texts = stringify_keys(keys_with_text)
      return [] if texts.empty?
      return skip_without_credentials(texts) unless @provider.credentials?

      review = Quality::AiReview.new(provider: @provider, model: config.quality_model,
                                     instructions: quality_prompt(locale), locale:, log: method(:log))
      begin
        review.call(texts)
      ensure
        @unreviewed = review.unreviewed.freeze
      end
      review.findings
    end

    private

    def check_text(key, text, locale)
      suggestions = []
      suggestions.concat(Quality::StaticRules.universal_fixes(key, text, locale))
      suggestions.concat(Quality::StaticRules.check(key, text, locale))
      suggestions.concat(@terminology.check(key, text, locale))
      suggestions.concat(Quality::BritishSpellings.check(key, text, locale)) if british_spellings_for?(locale)
      suggestions << long_text_suggestion(key, text, locale) if text.length > LONG_TEXT_THRESHOLD
      suggestions.compact
    end

    def stringify_keys(texts)
      texts.each_with_object({}) do |(key, text), all|
        raise Error, "Duplicate key #{key.to_s.inspect} (e.g. :#{key} and \"#{key}\")" if all.key?(key.to_s)

        all[key.to_s] = text
      end
    end

    def british_spellings_for?(locale)
      config.british_spellings? && locale.to_s == config.source_locale.to_s
    end

    def long_text_suggestion(key, text, locale)
      {
        key:, text: truncate(text, 100), locale:,
        category: :length,
        issue: "Text is very long (#{text.length} chars) - consider splitting",
        severity: :info, source: :static
      }
    end

    def scoped_translations(locale, prefix:, keys:)
      translations = load_locale_translations(locale)
      return slice_keys(translations, keys, locale) if keys
      return translations unless prefix

      scoped = translations.select { |key, _| key.start_with?(prefix) }
      raise Error, "No keys match prefix #{prefix.inspect} in #{locale}" if scoped.empty?

      scoped
    end

    def slice_keys(translations, keys, locale)
      missing = keys - translations.keys
      raise Error, "quality: key(s) not found in #{locale}: #{missing.join(", ")}" if missing.any?

      translations.slice(*keys)
    end

    def ai_sample(translations, locale)
      sample_size = [translations.size, config.quality_sample_size].min
      sample = translations.to_a.sample(sample_size).to_h
      suggest_improvements(sample, locale)
    end

    def skip_without_credentials(texts)
      warn "⚠️  No LLM credentials — skipping AI suggestions"
      @unreviewed = texts.transform_values { { "error" => MissingCredentialsError.name } }.freeze
      []
    end

    # The changed files' content, and the suggestions whose text is in no file.
    # All fixes of one text are applied together: the first would otherwise
    # change the text the next one looks for. Longest text first, because a
    # short one can be part of it.
    def apply_fixes(locale, fixable)
      changed = {}
      unapplied = fixable.group_by { |suggestion| suggestion[:text] }.sort_by { |text, _| -text.length }.to_h
      fixes = unapplied.transform_values { |all| all.map { |suggestion| suggestion[:fix] } }

      locale_files(locale).each do |file|
        original = File.read(file)
        content = fixes.reduce(original) do |current, (text, text_fixes)|
          next current unless current.include?(text)

          unapplied.delete(text)
          current.gsub(text) { text_fixes.reduce(text) { |fixed, fix| apply_case_preserving_fix(fixed, fix) } }
        end
        changed[file] = content if content != original
      end
      [changed, unapplied.values.flatten]
    end

    def warn_unapplied(suggestions)
      suggestions.each do |suggestion|
        warn "⚠️  Not fixed: #{suggestion[:key]} (#{suggestion[:issue]}): its text is not on one line in its file"
      end
    end

    def apply_case_preserving_fix(text, fix)
      text.gsub(/\b#{Regexp.escape(fix[:from])}\b/i) do |match|
        if match == match.upcase then fix[:to].upcase
        elsif match[0] == match[0].upcase then fix[:to].capitalize
        else fix[:to]
        end
      end
    end

    def quality_prompt(locale)
      <<~PROMPT
        Review these UI translations for #{config.context}.
        Suggest improvements for clarity, professionalism, and user-friendliness.
        #{glossary_section(locale)}#{language_guide_section(locale)}
        For each translation that needs improvement, provide:
        1. The issue (brief)
        2. Suggested improvement
        3. Severity: "error" (must fix), "warning" (should fix), "info" (nice to have)

        Only include translations that actually need changes.
        Return ONLY a raw JSON object, with no surrounding prose and no markdown
        code fences: {"key": {"issue": "...", "suggestion": "...", "severity": "..."}}

        Locale: #{locale}
      PROMPT
    end

    def glossary_section(locale)
      lines = Glossary.new(config.glossary).prompt_lines(locale)
      return "" if lines.empty?

      "\n#{config.context} terminology:\n#{lines.map { |line| "        #{line}" }.join("\n")}\n"
    end

    def language_guide_section(locale)
      guide = config.language_guide(locale)
      guide.empty? ? "" : "\n#{guide}\n"
    end

    def locale_files(locale)
      Dir.glob(["**/*.#{locale}.yml", "#{locale}.yml"].map { |name| File.join(config.locales_dir, name) }).uniq
    end

    def load_locale_translations(locale)
      translations = {}
      locale_files(locale).each do |file|
        content = YAML.load_file(file)
        next unless content.is_a?(Hash) && content[locale]

        KeyFlattener.flatten(content[locale]).each do |key, value|
          translations[key] = value if value.is_a?(String)
        end
      end
      return translations if translations.any? || configured?(locale)

      raise Error, "No translations found for #{locale}, which is not a configured locale either"
    end

    def configured?(locale) = config.target?(locale) || locale.to_s == config.source_locale.to_s

    def truncate(text, length)
      text.length > length ? "#{text[0, length]}..." : text
    end

    def log(message, level: :info)
      logger&.public_send(level, message)
      warn(message) if verbose
    end
  end
end
