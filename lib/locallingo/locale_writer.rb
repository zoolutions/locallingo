# frozen_string_literal: true

require "yaml"
require_relative "key_flattener"

module Locallingo
  # Writes translations into one target locale's files. Internal to Manager.
  #
  # A key goes to every file that already holds it, or holds a value of another
  # shape in its place: written elsewhere, the old value would stay and could be
  # the one that is read. Any other key goes to its `<namespace>.<locale>.yml`.
  class LocaleWriter
    def initialize(locales_dir:, locale:)
      @locales_dir = locales_dir
      @locale = locale
    end

    # Writes +translations+ (flat key => text), or nothing on a dry run. Returns
    # the keys of the texts that are gone because the source has another shape.
    def call(translations, dry_run: false)
      return [] if translations.empty?

      contents = read_files
      before = text_keys(contents)
      # Placed before any is written: the first key of a block changes the shape
      # that tells where the others go.
      placed = translations.keys.to_h { |key| [key, files_for(contents, key)] }
      placed.each do |key, files|
        files.each { |file| KeyFlattener.set_nested_value(tree(contents, file), key, translations[key]) }
      end
      placed.values.flatten.uniq.each { |file| File.write(file, contents[file].to_yaml) } unless dry_run

      before - text_keys(contents)
    end

    private

    # `{ path => content }`. A file without translations (empty, or only
    # comments) reads as an empty tree.
    def read_files
      Dir.glob(["**/*.#{@locale}.yml", "#{@locale}.yml"], base: @locales_dir).to_h do |name|
        path = File.join(@locales_dir, name)
        content = YAML.load_file(path)
        content = {} unless content.is_a?(Hash)
        content[@locale] = {} unless content[@locale].is_a?(Hash)
        [path, content]
      end
    end

    def tree(contents, file) = (contents[file] ||= { @locale => {} })[@locale]

    def files_for(contents, key)
      holding = contents.keys.select { |file| KeyFlattener.holds?(tree(contents, file), key) }
      holding.empty? ? [namespace_file(contents, key)] : holding
    end

    def namespace_file(contents, key)
      name = "#{KeyFlattener.parse_key_segments(key).first[:key]}.#{@locale}.yml"
      contents.keys.select { |file| File.basename(file) == name }.min || File.join(@locales_dir, name)
    end

    def text_keys(contents)
      contents.values.flat_map do |content|
        KeyFlattener.flatten(content[@locale]).select { |_key, value| value.is_a?(String) }.keys
      end.uniq
    end
  end
end
