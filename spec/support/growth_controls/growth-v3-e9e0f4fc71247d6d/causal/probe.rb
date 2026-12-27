# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json'
require 'legion/logging'
require 'legion/settings'
require 'legion/extensions/mind_growth/settings'
require 'legion/extensions/mind_growth/helpers/canary'
require 'legion/extensions/codegen'
require 'legion/extensions/mind_growth/helpers/approved_source_set'

candidate = File.expand_path(ENV.fetch('GROWTH_CANDIDATE_A'))
eval(File.binread(candidate), TOPLEVEL_BINDING, candidate) # rubocop:disable Security/Eval
fixture = Legion::JSON.load(File.binread(ENV.fetch('GROWTH_CAUSAL_FIXTURE')))
source = fixture.fetch(:source)
path = fixture.fetch(:path)
proof = fixture.fetch(:proof)
scope = fixture.fetch(:repair_scope)
Legion::Settings.get.load_module_settings(extensions: { mind_growth: Legion::Extensions::MindGrowth.default_settings })
points = Legion::Extensions::MindGrowth::Helpers::CandidateRepairScope.new.descriptors(sources: { path => source }, scope: scope)
raise 'no native statement descriptor' unless points
reader = Legion::Extensions::MindGrowth::Helpers::Canary.new
context = reader.send(:prepare_verification_context, parent: proof.slice(:kind, :id), proof: proof,
                      scope: scope, sources: { path => source }, points: points, selected_baseline_current: false)
raise "preparation refused: #{context}" if context
invocation = reader.send(:verified_request_invocation)
raise 'native nested request invocation absent' unless invocation
result = reader.send(:verification_result, bytes: invocation[:input], invocation: invocation, observation: true)
raise "request held: #{result}" unless result[:success]
File.binwrite(ENV.fetch('GROWTH_CAUSAL_OUT'), Legion::JSON.dump(result))
