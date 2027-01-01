# frozen_string_literal: true

module C45
  def self.call(statuses:, tallies:, **)
    statuses.to_h { |s| [s, tallies[s] || 0] }
  end
end
