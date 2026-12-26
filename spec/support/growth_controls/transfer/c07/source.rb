# frozen_string_literal: true

module C07
  def self.call(rows:, tag:, **)
    row = rows.find { |item| item[:p] == tag }
    row ? (row[:q] || 'vacant') : 'vacant'
  end
end
