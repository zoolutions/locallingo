# frozen_string_literal: true

require_relative "drift"

module Locallingo
  # The one rule for what a target locale's state must hold, given its locale
  # files. `translate` and `sync` apply it and the state_drift validator
  # reports what it would change, so the three cannot disagree.
  #
  # - An entry whose key is gone from the target files is pruned, unless it is
  #   `manual` and the source still has the key: the flag is what keeps
  #   `translate` from filling a value a person removed.
  # - A key in both source and target without a complete entry gets the missing
  #   hashes from the current values.
  # - An existing source_hash, target_hash or manual flag is never changed, so
  #   outdated and hand-edited translations stay visible.
  class StateReconciler
    # `state` is the reconciled state. `pruned` and `recorded` are sorted keys;
    # `pruned_manual` is the part of `pruned` that carried a manual flag.
    Result = Data.define(:state, :pruned, :pruned_manual, :recorded) do
      def changed? = pruned.any? || recorded.any?

      # The same result without +keys+ in its lists.
      def except(keys)
        with(pruned: pruned - keys, pruned_manual: pruned_manual - keys, recorded: recorded - keys)
      end
    end

    def initialize(drift: Drift.new)
      @drift = drift
    end

    # +source+ and +target+ are flat key => value hashes; +state+ is the target
    # locale's loaded state, which is not modified.
    def call(source:, target:, state:)
      dead, live = state.partition { |key, entry| dead?(key, entry, source, target) }.map(&:to_h)
      recorded = target.keys.select { |key| source.key?(key) && !complete?(state[key]) }.sort

      recorded.each { |key| live[key] = completed(state[key], source[key], target[key]) }

      Result.new(state: live, pruned: dead.keys.sort, recorded:,
                 pruned_manual: dead.select { |_key, entry| @drift.manual?(entry) }.keys.sort)
    end

    private

    def dead?(key, entry, source, target)
      !target.key?(key) && !(source.key?(key) && @drift.manual?(entry))
    end

    def complete?(entry) = entry.is_a?(Hash) && !entry["source_hash"].nil? && !entry["target_hash"].nil?

    def completed(entry, source, target)
      @drift.record(source:, target:).merge(entry.is_a?(Hash) ? entry.compact : {})
    end
  end
end
