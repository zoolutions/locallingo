# frozen_string_literal: true

require "json"
require "zlib"
require "fileutils"

module Locallingo
  # Reads and writes the source-hash drift state under `state_dir`.
  #
  # State is split into one JSON file per top-level namespace and locale
  # (`accounts.de.json`, ...) so diffs stay small and reviewable. Each entry
  # records the source hash a key was translated from, so a later source change
  # marks the translation outdated. Optionally a `target_hash` and `manual` flag
  # are tracked so hand-edited target values can be protected from overwrites.
  #
  # A file is canonical when its keys are sorted and it is pretty-printed JSON
  # with a trailing newline (#canonical). Saves write canonical files but leave
  # a file alone while its parsed content is unchanged, whatever its layout;
  # #normalize puts every file in canonical form.
  class StateStore
    attr_reader :state_dir

    def initialize(state_dir)
      @state_dir = state_dir
      FileUtils.mkdir_p(@state_dir)
    end

    # CRC32 hash — fast and compact (8 hex chars).
    def self.hash(text)
      format("%08x", Zlib.crc32(text.to_s))
    end

    def hash(text) = self.class.hash(text)

    # The canonical bytes of a state file holding +keys+.
    def self.canonical(keys) = "#{JSON.pretty_generate(keys.sort.to_h)}\n"

    # Load the combined state for a locale (merged across its namespace files).
    # A key found in two files raises: picking one would silently drop the
    # other's hashes and manual flag.
    def load(locale)
      read_files(locale).values.reduce({}, :merge)
    end

    # Save a locale's state, split back into per-namespace files. A file whose
    # parsed content is unchanged is left untouched, whatever its key order, so
    # unrelated namespaces never churn in diffs. Namespace files that no longer
    # have keys are removed. Returns the keys moved out of another namespace's
    # file, as `[key, from basename, to basename]`.
    #
    # A key found in two files raises before anything is written, as in #load.
    def save(locale, locale_state)
      existing = read_files(locale)
      wanted = by_file(locale, locale_state)

      wanted.each do |file, keys|
        File.write(file, self.class.canonical(keys)) unless existing[file] == keys
      end
      (existing.keys - wanted.keys).each { |file| File.delete(file) }

      moves(existing, wanted)
    end

    # Rewrite every state file of +locale+ in canonical form without changing
    # the parsed state: keys sorted, misplaced keys moved to their own file.
    # Returns the basenames of the files rewritten or removed (only listed on a
    # dry run).
    def normalize(locale, dry_run: false)
      state = load(locale)
      present = state_files(locale)
      wanted = by_file(locale, state)

      rewrite = wanted.reject { |file, keys| present.include?(file) && canonical?(file, keys) }
      remove = present - wanted.keys
      unless dry_run
        rewrite.each { |file, keys| File.write(file, self.class.canonical(keys)) }
        remove.each { |file| File.delete(file) }
      end
      (rewrite.keys + remove).map { |file| File.basename(file) }.sort
    end

    # The basenames of +locale+'s state files, sorted, whatever they hold.
    def files(locale) = state_files(locale).map { |file| File.basename(file) }.sort

    # Delete +locale+'s state files without reading them.
    def remove(locale) = state_files(locale).each { |file| File.delete(file) }

    private

    def canonical?(file, keys) = File.read(file, encoding: "UTF-8") == self.class.canonical(keys)

    def state_files(locale) = Dir.glob(File.join(state_dir, "*.#{locale}.json"))

    def file_for(locale, key) = File.join(state_dir, "#{key.split(".").first}.#{locale}.json")

    # `{ file => parsed keys }` for every state file of +locale+. A key found
    # in two files raises: picking one would silently drop the other's hashes
    # and manual flag.
    def read_files(locale)
      files = state_files(locale).to_h { |file| [file, read(file)] }
      origins = {}
      files.each do |file, keys|
        keys.each_key do |key|
          raise_duplicate(key, origins[key], file) if origins.key?(key)

          origins[key] = file
        end
      end
      files
    end

    def read(file)
      keys = JSON.parse(File.read(file, encoding: "UTF-8"))
      return keys if keys.is_a?(Hash)

      raise Error, "State file #{File.basename(file)} must hold a JSON object of key => entry. " \
                   "Fix it manually or restore it from git."
    rescue JSON::ParserError => e
      raise Error,
            "Corrupted state file #{File.basename(file)}: #{e.message}\n" \
            "This would cause state loss. Fix the JSON manually or restore from git."
    end

    def by_file(locale, locale_state)
      locale_state.each_with_object({}) do |(key, value), groups|
        (groups[file_for(locale, key)] ||= {})[key] = value
      end
    end

    def moves(existing, wanted)
      wanted.flat_map do |file, keys|
        keys.each_key.filter_map do |key|
          from = existing.find { |other, other_keys| other != file && other_keys.key?(key) }&.first
          [key, File.basename(from), File.basename(file)] if from && !existing[file]&.key?(key)
        end
      end
    end

    def raise_duplicate(key, first, second)
      files = [first, second].map { |file| File.basename(file) }.sort
      raise Error, "State key #{key} is in both #{files.join(" and ")}; keep one and rerun."
    end
  end
end
