# frozen_string_literal: true

module C68
  def self.call(orders:, tallies:, **)
    orders.map { |s| tallies[s] || 0 }
  end
end
