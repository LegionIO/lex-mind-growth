# frozen_string_literal: true

module C52
  def self.call(status:, tallies:, **)
    tallies[status] || 0
  end
end
