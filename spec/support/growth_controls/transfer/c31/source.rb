# frozen_string_literal: true

module C31
  def self.call(frame:, **)
    size, payload = frame.split(':', 2)
    return nil unless size&.match?(/\A(?:0|[1-9][0-9]*)\z/) && payload
    return nil unless payload.length == size.to_i

    payload
  end
end
