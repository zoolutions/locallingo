# frozen_string_literal: true

require "yaml"
require "erb"

require_relative "glossary"

module Locallingo
  # Loads and resolves `.locallingo.yml`.
  #
  # The file has a `defaults:` block that applies to the whole app, plus an
  # optional `packages:` list. Each package entry deep-merges onto `defaults`,
  # so a package only lists the keys it changes. With no `packages:` (the common
  # case), the resolved config is just `defaults` merged over the shipped
  # `config/locallingo.default.yml`.
  #
  # Typed readers expose everything the Manager/QualityChecker/CLI need, so no
  # other class parses raw config hashes.
  #
  # The file is read when a Configuration is built (the CLI builds one per run)
  # and never cached in the process, so an edit applies to the next run.
  class Configuration
    CONFIG_FILENAMES = %w[.locallingo.yml .locallingo.yaml].freeze
    DEFAULT_CONFIG_PATH = File.expand_path("../../config/locallingo.default.yml", __dir__).freeze

    attr_reader :root_path, :package, :data

    # Resolve config for +root_path+, optionally scoped to a +package+ path from
    # the `packages:` list.
    def self.load(root_path: Dir.pwd, package: nil)
      new(root_path:, package:)
    end

    # Resolve config from YAML +text+ (what a `.locallingo.yml` holds, ERB
    # included) instead of the file under +root_path+, merged over the shipped
    # defaults the same way.
    def self.parse(text, root_path: Dir.pwd, package: nil)
      new(root_path:, package:, source: text)
    end

    # +source+ is YAML text read in place of the config file (see .parse).
    def initialize(root_path: Dir.pwd, package: nil, data: nil, source: nil)
      @root_path = File.expand_path(root_path)
      @package = package
      @data = data || resolve(source)
    end

    # --- locations -----------------------------------------------------------

    # The directory config paths resolve against — the package path when scoped,
    # else the app root.
    def base_path
      package ? File.join(root_path, package) : root_path
    end

    def source_locale = data.fetch("source_locale")
    def target_locales = Array(data.fetch("target_locales"))
    def all_locales = [source_locale, *target_locales].uniq

    # +locale+ is the source locale and not a target too: nothing is translated
    # into it, and it keeps no drift state.
    def source_only?(locale) = locale.to_s == source_locale.to_s && !target?(locale)

    def target?(locale) = target_locales.any? { |target| target.to_s == locale.to_s }

    def locales_dir = File.join(base_path, data.fetch("locales_dir"))
    def state_dir = File.join(base_path, data.fetch("state_dir"))
    def exceptions_dir = File.join(state_dir, "exceptions")
    def log_file = File.join(state_dir, "translation.log")

    # --- provider / models ---------------------------------------------------

    def provider = data.fetch("provider").to_sym
    def translate_model = dig("translate", "model")
    def batch_size = dig("translate", "batch_size")
    def max_batch_chars = dig("translate", "max_batch_chars")
    def pause = dig("translate", "pause") || 1.0
    def quality_model = dig("quality", "model")
    def quality_sample_size = dig("quality", "sample_size")
    def british_spellings? = !!dig("quality", "british_spellings")
    def terminology_setting = dig("quality", "terminology")

    # Token patterns (`translate.placeholders`, regex strings compiled with
    # Regexp::MULTILINE, so `.` spans lines) whose matches a Translator must
    # keep unchanged; [] by default.
    def placeholders
      Array(dig("translate", "placeholders")).map { |pattern| compile_placeholder(pattern) }.freeze
    end

    # --- prompt scaffolding --------------------------------------------------

    def context = data.fetch("context", "a business application")
    def placeholder_style = data.fetch("placeholder_style", "%<name>s, %<count>s")
    # `term => hint` (a String) or `term => { "meaning" =>, "targets" => { locale => term } }`;
    # raises Locallingo::Error on a malformed entry (see Glossary).
    def glossary = Glossary.validate!(data.fetch("glossary", {}) || {})

    # Extra per-locale style text appended to the translation prompt. A value of
    # `{ "file" => path }` is read from disk (relative to base_path); a String is
    # used verbatim. Returns "" when none is configured.
    def language_guide(locale)
      guide = (data.fetch("language_guides", {}) || {})[locale.to_s]
      return "" if guide.nil?
      return guide.to_s unless guide.is_a?(Hash) && guide["file"]

      path = File.expand_path(guide["file"], base_path)
      File.exist?(path) ? File.read(path) : ""
    end

    # Human-readable language name for a locale, from the guide config or a small
    # built-in map, falling back to the locale code itself.
    def language_name(locale)
      BUILTIN_LANGUAGE_NAMES[locale.to_s] || locale.to_s
    end

    # --- validators / strictness ---------------------------------------------

    def validator_enabled?(name)
      !!dig("validators", name.to_s)
    end

    # Violation types (symbols) a strict tier fails on. +tier+ is :strict or
    # :strict_all.
    def strict_types(tier)
      Array(dig("strict", tier.to_s)).map(&:to_sym)
    end

    # --- hooks ---------------------------------------------------------------

    def after_translate = Array(data.fetch("after_translate", []))

    BUILTIN_LANGUAGE_NAMES = {
      "en" => "English", "de" => "German", "sv" => "Swedish", "fr" => "French",
      "af" => "Afrikaans", "es" => "Spanish", "it" => "Italian",
      "nl" => "Dutch", "pt" => "Portuguese", "da" => "Danish",
      "nb" => "Norwegian", "no" => "Norwegian", "fi" => "Finnish"
    }.freeze

    private

    def dig(*keys) = data.dig(*keys)

    def compile_placeholder(pattern)
      return pattern.dup.freeze if pattern.is_a?(Regexp)
      unless pattern.is_a?(String)
        raise Error, "translate.placeholders: expected a regex string, got #{pattern.inspect}"
      end

      Regexp.new(pattern, Regexp::MULTILINE).freeze
    rescue RegexpError => e
      raise Error, "translate.placeholders: #{pattern.to_s.inspect} is not a valid regular expression (#{e.message})"
    end

    # Merge: shipped defaults <- user `defaults:` <- selected `packages:` entry.
    def resolve(source)
      document, origin = user_config(source)
      merged = deep_merge(shipped_defaults, document.fetch("defaults", {}) || {})
      merged = deep_merge(merged, package_overrides(document, origin)) if package && origin
      merged
    end

    def shipped_defaults
      load_yaml(DEFAULT_CONFIG_PATH).fetch("defaults", {})
    end

    # The user's config and where it came from: the +source+ text, else the
    # config file under root_path, else nothing.
    def user_config(source)
      return [parse_yaml(source), "the given YAML"] if source

      file = config_file
      file ? [load_yaml(file), file] : [{}, nil]
    end

    def package_overrides(document, origin)
      packages = document.fetch("packages", []) || []
      entry = packages.find { |p| p["path"] == package }
      raise Error, "No package #{package.inspect} in #{origin}" unless entry

      entry.except("path")
    end

    def config_file
      CONFIG_FILENAMES
        .map { |name| File.join(root_path, name) }
        .find { |path| File.exist?(path) }
    end

    def load_yaml(path) = parse_yaml(File.read(path))

    def parse_yaml(text)
      YAML.safe_load(ERB.new(text).result(erb_binding), aliases: true) || {}
    end

    # ERB's default binding is TOPLEVEL_BINDING, which a non-main Ractor cannot
    # reach; a blank object's binding evaluates the same templates. The string
    # form, not a block: a block would resolve constants from inside
    # Locallingo::Configuration (`Settings` would be Locallingo::Settings), the
    # string resolves them from the top level, as TOPLEVEL_BINDING did.
    def erb_binding = Object.new.instance_eval("binding", __FILE__, __LINE__)

    def deep_merge(base, override)
      base.merge(override) do |_key, base_val, override_val|
        if base_val.is_a?(Hash) && override_val.is_a?(Hash)
          deep_merge(base_val, override_val)
        else
          override_val
        end
      end
    end
  end
end
