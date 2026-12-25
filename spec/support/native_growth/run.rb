#!/usr/bin/env ruby
# frozen_string_literal: true

# Run from an existing compatible LegionIO bundle. This script observes a real
# stock daemon; it does not replace its service, job runner, evaluator or model.
require_relative 'driver'

if $PROGRAM_NAME == __FILE__
  host = ENV.fetch('LEGION_NATIVE_HOST')
  summary = NativeGrowthIntegration::Driver.new(host: host).run
  $stdout.write("#{Legion::JSON.dump(summary)}\n")
end
