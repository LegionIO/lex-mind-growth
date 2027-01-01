# frozen_string_literal: true

module C19
  def self.call(record:, key:, fallback:, **)
    record[key.to_sym] || fallback
  end
end
