# frozen_string_literal: true

# This runs only as part of the release RSpec regression. It reads an actual
# native test record and uses the normal service-loading path without preloads.
require 'bundler/setup'
require 'rspec/core'
require 'spec_helper'
require 'legion/data/local'
require 'legion/extensions/eval'

profile = Legion::JSON.load(File.binread(ARGV.fetch(0)))
result = nil
Legion::Settings.with_overlay(**profile) do
  loaded_before = defined?(Legion::Extensions::Codegen::Client) ? true : false
  record = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new.verified(verification_id: ARGV.fetch(1))
  result = { codegen_loaded_before: loaded_before, codegen_loaded_after: defined?(Legion::Extensions::Codegen::Client) ? true : false,
             verification_id: record && record[:verification_id] }
end
File.write(ARGV.fetch(2), Legion::JSON.dump(result))
