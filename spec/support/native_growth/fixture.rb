# frozen_string_literal: true

# Deliberately incomplete mechanics input. This is not a project repair or an
# autonomous-improvement result; the host test must observe its actual failure.
module NativeGrowthFixture
  def self.normalize(value:, **)
    value.downcase
  end
end
