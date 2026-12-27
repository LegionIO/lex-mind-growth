# frozen_string_literal: true

require 'json'

module C77
  def self.call(context:, feedback:, limit:, mirror: false, **)
    message = context.merge(feedback: feedback)
    ::JSON.generate(message).bytesize <= limit ? message : context
  end
end
