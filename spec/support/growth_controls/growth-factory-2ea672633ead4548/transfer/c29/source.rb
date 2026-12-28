# frozen_string_literal: true

require 'json'

module C29
  def self.call(completeness:, tasks_failed:, review_status:, check_failed:, dimension_measured:, **)
    return %w[unassessed no_tasks] if completeness.nil?
    return %w[failed generation_failed] if tasks_failed.positive?
    return %w[failed validation_failed] if review_status == 'failed' && check_failed && dimension_measured
    return %w[unassessed missing_checks] unless dimension_measured
    return %w[failed validation_failed] if review_status == 'failed'

    %w[passed ok]
  end
end
