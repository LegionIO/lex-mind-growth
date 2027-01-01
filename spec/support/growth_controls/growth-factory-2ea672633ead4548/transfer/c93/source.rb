# frozen_string_literal: true

require 'json'

module C93
  def self.call(completeness:, tasks_failed:, review_status:, failed_check:, scores:, **)
    any_measured = scores.values.compact.any?
    return %w[unassessed no_tasks] if completeness.nil?
    return %w[failed generation_failed] if tasks_failed.positive?
    return %w[failed validation_failed] if review_status == 'failed' && failed_check && any_measured
    return %w[unassessed missing_checks] unless any_measured
    return %w[failed validation_failed] if review_status == 'failed'

    %w[passed ok]
  end
end
