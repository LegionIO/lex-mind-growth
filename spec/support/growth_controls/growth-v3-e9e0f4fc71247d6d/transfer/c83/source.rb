# frozen_string_literal: true

require 'json'

module C83
  def self.call(context:, feedback:, limit:, mirror: false, **)
    request = { task: context, obligations: feedback }
    ::JSON.generate(request).bytesize >= limit ? context : request
  end
end
