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
require_relative '../native_structured_transport'

input = Legion::JSON.load(File.binread(ARGV.fetch(0)))
helpers = Legion::Extensions::MindGrowth::Helpers
job = input.fetch(:job)
root = job.fetch(:base_path)
route = job.dig(:local_verification, :enrollment, :route)
limit = job.dig(:canary_limits, :output_tokens)
reviews = []
Legion::LLM.define_singleton_method(:started?) { true }
transport = NativeStructuredTransport.new(route: route, limit: limit) do |arguments|
  raise 'primary attempted another generation' if arguments.dig(:caller, :operation).to_s == 'local_verification_repair'

  reviews << arguments
  raise 'primary attempted another independent review' unless reviews.one?

  public_route = route.slice(:provider, :model)
  unless arguments.slice(:provider, :model) == public_route && arguments[:messages].is_a?(Array) &&
         arguments[:caller_max_tokens].nil? && arguments[:max_tokens] == limit &&
         !arguments.key?(:tools) && !arguments.key?(:tool_choice)
    raise 'primary review changed its pinned policy'
  end

  { data:       { recommendation: 'approve', confidence: 1.0, issues: [], explanation: 'Deterministic independent review boundary.' },
    fixture_id: 'retained-next-independent-review' }
end
native_chat = Legion::LLM.method(:chat)
Legion::LLM.define_singleton_method(:chat) do |**arguments|
  transport.invoke(arguments: arguments) { native_chat.call(**arguments) }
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
  unless evaluated[:success] == true && verification && verification[:success] == true &&
         verification[:qualified] == true && verification[:approved] == true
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

    request = record.fetch(:binding).fetch(:request)
    unless request == job.dig(:local_verification, :request) &&
           request[:scope_sha256] == job.dig(:local_adoption, :source_scopes, :feedback)
      raise 'approval did not use the fresh feedback job authority'
    end

    adoption = evaluated[:adoption]
    unless adoption && adoption[:success] == true && adoption[:status].to_s == 'selected' &&
           adoption[:verification_id] == verification[:verification_id] &&
           adoption[:producer_generation_id] == record.dig(:binding, :admission, :generation_id) &&
           adoption[:parent_generation_id] == descriptor.dig(:reference, :generation_id) &&
           adoption[:transition_role] == 'feedback' && evaluated.dig(:handoff, :status) == :restart_required
      raise "approved repair was not selected through native adoption: #{evaluated.inspect}"
    end

    adopter = helpers::LocalAdoption.new
    selected = adopter.pending_selection
    reference = adoption.fetch(:reference)
    unless selected[:success] && selected[:status] == :restart_required && selected[:reference] == reference &&
           reference != descriptor[:reference] && selected[:verification_id] == verification[:verification_id]
      raise "approved child is not the durable selection: #{selected.inspect}"
    end

    manifest = Legion::JSON.load(File.binread(adoption.fetch(:selected_manifest_path)))
    transition = manifest.fetch(:source_set).fetch(:transition)
    unless transition == { feature: 'feedback', verification_id: verification[:verification_id],
                           parent_reference: descriptor[:reference], parent_source_set_sha256: descriptor[:source_set_sha256] }
      raise "selected child lost its exact immediate parent: #{transition.inspect}"
    end

    parent = adopter.parent_snapshot(reference: reference, current: true)
    retained = helpers::RetainedRepairUse.authenticate(root: descriptor[:root])
    raise 'selected child has a substituted parent snapshot' unless retained && parent == retained[:snapshot]
    unless adoption[:source_digests].transform_keys(&:to_s).fetch(request[:path]) == record.dig(:binding, :candidate_digests).values.fetch(0)
      raise 'selected child does not contain the independently approved feedback'
    end

    { primary_pid: Process.pid, before_pid: before[:pid], candidate_pid: after[:pid],
      success: evaluated[:success], qualified: verification[:qualified], approved: verification[:approved], review_calls: reviews.size,
      verification_id: verification[:verification_id], generation_id: record.dig(:binding, :admission, :generation_id),
      adoption: adoption, handoff: evaluated[:handoff], parent_reference: parent[:reference],
      scope_sha256: request[:scope_sha256], transition: transition,
      dispatch_recorded: File.file?(File.join(root, 'repair-dispatched.json')),
      proposer_loaded: helpers::LocalAdoption.loaded&.dig(:loaded) == true }
  end
end
transport.close
puts Legion::JSON.dump(result)
