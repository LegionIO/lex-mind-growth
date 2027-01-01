# frozen_string_literal: true

require 'json'

module C91
  def self.call(context:, feedback:, limit:, mirror: false, **)
    request = context.merge(feedback: feedback)
    request[:copy] = feedback if mirror
    ::JSON.generate(request).bytesize <= limit ? request : context
  end
end
