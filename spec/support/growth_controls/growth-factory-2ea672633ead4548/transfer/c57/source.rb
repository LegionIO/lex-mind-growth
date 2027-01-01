# frozen_string_literal: true

require 'json'

module C57
  def self.call(completeness:, tasks_failed:, review_status:, checks:, **)
    has_failed = checks.any? { |c| c[:status] == 'failed' && c[:success] == false }
    has_measured = checks.any? { |c| c[:measured] == true }
    return %w[unassessed no_tasks] if completeness.nil?
    return %w[failed generation_failed] if tasks_failed.positive?
    return %w[failed validation_failed] if review_status == 'failed' && has_failed && has_measured
    return %w[unassessed missing_checks] unless has_measured
    return %w[failed validation_failed] if review_status == 'failed'

    %w[passed ok]
  end
end
