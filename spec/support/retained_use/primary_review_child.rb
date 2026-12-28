# frozen_string_literal: true

# The preceding process supplies an upstream retained-parent fixture and a real
# cold-produced repair. Only the final reviewer transport is deterministic here;
# baseline replay, candidate execution, custody and approval use native consumers.
require 'bundler/setup'
require 'legion/json'
require 'legion/settings'
require 'legion/extensions/codegen'
require 'legion/extensions/eval'
Legion::Settings.with_overlay(extensions: { mind_growth: { enabled: false } }) do
  require 'legion/extensions/mind_growth/runners/orchestrator'
end
require 'legion/extensions/mind_growth/helpers/successor_worker'
require 'legion/extensions/mind_growth/helpers/growth_reactor'

input = Legion::JSON.load(File.binread(ARGV.fetch(0)))
helpers = Legion::Extensions::MindGrowth::Helpers
job = input.fetch(:job)
root = job.fetch(:base_path)
route = job.dig(:local_verification, :enrollment, :route)
limit = job.dig(:canary_limits, :output_tokens)
reviews = []
Legion::LLM.define_singleton_method(:started?) { true }
Legion::LLM.define_singleton_method(:structured) do |**arguments|
  raise 'primary attempted another generation' if arguments.dig(:caller, :operation).to_s == 'local_verification_repair'

  reviews << arguments
  raise 'primary attempted another independent review' unless reviews.one?

  { valid:    true,
    data:     { recommendation: 'approve', confidence: 1.0, issues: [], explanation: 'Deterministic independent review boundary.' },
    metadata: { request_id: 'retained-next-independent-review', routing: route, stop: { reason: 'end_turn' },
                output_limit: { requested_max_tokens: limit, effective_max_tokens: limit }, tokens: { output: 32 } } }
end

result = Legion::Settings.with_overlay(input.fetch(:profile)) do
  descriptor = job.dig(:local_adoption, :retained_parent)
  disposition = helpers::GrowthReactor.new(root: descriptor[:root]).recorded_disposition
  unless disposition && disposition[:status] == :closed && disposition[:retained_parent] == descriptor
    raise "retained activation never released the prior slot: #{disposition.inspect}"
  end

  tree = helpers::RetainedRepairUse.source_root(descriptor: descriptor, feature_set: descriptor[:feature_set], current: true)
  raise 'retained source tree does not match the next repair base' unless tree == job.dig(:local_verification, :request, :source_root)

  trace = { started_at: Time.now.utc, steps: [] }
  evaluated = Legion::Extensions::MindGrowth::Runners::Orchestrator.send(
    :run_validated_trial, trace: trace, job: job, contract: input.fetch(:contract), root: root
  )
  verification = evaluated[:verification]
  unless verification && verification[:qualified] == true && verification[:approved] == true
    raise "primary did not independently approve the saved repair: #{evaluated.inspect}"
  end
  raise 'primary loaded the retained proposer' if helpers::LocalAdoption.loaded&.dig(:loaded)
  raise 'primary did not perform exactly one review' unless reviews.one?

  helpers::SuccessorSettings.with_job(job: job) do
    record = helpers::CandidateVerification.new.verified(verification_id: verification.fetch(:verification_id))
    raise 'native reader rejected the independent approval' unless record

    before = record.dig(:baseline, :stages, :specs, :evidence)
    after = record.dig(:candidate, :stages, :specs, :evidence)
    raise 'review did not run distinct Eval children' unless before && after && before[:pid] != after[:pid]
    unless before[:counts][:failures] == 1 && after[:counts][:failures].zero? && after[:counts][:examples] == 3
      raise "unexpected independent review counts: #{[before[:counts], after[:counts]].inspect}"
    end

    { primary_pid: Process.pid, before_pid: before[:pid], candidate_pid: after[:pid],
      qualified: verification[:qualified], approved: verification[:approved], review_calls: reviews.size,
      verification_id: verification[:verification_id], generation_id: record.dig(:binding, :admission, :generation_id),
      dispatch_recorded: File.file?(File.join(root, 'repair-dispatched.json')),
      proposer_loaded: helpers::LocalAdoption.loaded&.dig(:loaded) == true }
  end
end
puts Legion::JSON.dump(result)
