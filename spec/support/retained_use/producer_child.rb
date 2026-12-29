# frozen_string_literal: true

# Permanent integration child. Prior approval/comparison and the confirmation
# panel are explicit upstream fixtures, not earned scores. Adoption, cold
# recovery, retention, the next Eval child, request production, scoped editor,
# proposal publication and observation-based confirmation all use real consumers.
require 'bundler/setup'
require 'tmpdir'
require 'etc'
require 'digest/sha2'
require 'fileutils'
require 'open3'
require 'rbconfig'
require 'socket'
require 'legion/json'
require 'legion/settings'
require 'legion/extensions/codegen'
require 'legion/extensions/eval'
require 'legion/extensions/mind_growth/helpers/candidate_repair'
require 'legion/extensions/mind_growth/helpers/candidate_verification'
require 'legion/extensions/mind_growth/helpers/local_adoption'
require 'legion/extensions/mind_growth/helpers/retained_repair_use'
require 'legion/extensions/mind_growth/helpers/retention_decision'
require 'legion/extensions/mind_growth/helpers/successor_worker'
require 'legion/extensions/mind_growth/helpers/successor_settings'
require_relative '../cold_handoff/fixture'
require_relative 'confirmation_fixture'

def sha(value:) = Digest::SHA256.hexdigest(value)

def cold_probe(worker:, fixture:)
  parent, child = UNIXSocket.pair
  script = File.expand_path('../cold_handoff/probe_worker.rb', __dir__)
  pid = Process.spawn(worker.send(:worker_environment), RbConfig.ruby, script, 3 => child,
                      unsetenv_others: true, close_others: true, in: File::NULL)
  child.close
  channel = Legion::Extensions::MindGrowth::Helpers::SuccessorWorker::Channel.new(socket: parent)
  channel.write(root: fixture.root, profile: worker.send(:profile), job: fixture.probe_job,
                parent: fixture.probe_parent, connected: false)
  message = channel.read
  _, status = Process.waitpid2(pid)
  raise "cold probe failed: #{message.inspect}" unless status.success?

  message.fetch(:result).merge(pid: message.fetch(:pid))
ensure
  parent&.close
  child&.close unless child&.closed?
end

def confirmation_boundary(root:, enrollment:, winner:)
  cases = (1..20).map { |index| "p#{index.to_s.rjust(2, '0')}" }
  rule = {
    schema_version: 1, native_path: { sealed_case_ids: %w[c07 c19 c31], min_case_lead: 1 },
    winner_confirmation: { planned: true, additional_case_ids: cases, min_case_lead_per_control: 2,
                           protected_losses_allowed: 0, blind_assignment: true },
    assistance_cost_bounds: { max_output_tokens: 65_536, max_revisions: 1 },
    decisions: { decline_reasons: %w[margin_missed regression bounds_exceeded],
                 defer_reasons:   %w[panel_unavailable_at_freeze incomplete_evidence execution_uncertain] }
  }
  Legion::Extensions::MindGrowth::SpecSupport::RetainedConfirmationFixture.build(
    root: root, enrollment: enrollment, winner: winner, rule: rule
  )
  original_new = Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation.method(:new)
  Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation.define_singleton_method(:new) do |root:|
    instance = original_new.call(root: root)
    # Only upstream execution is synthetic. Native confirmation replay, verdict
    # authentication and all later exec'd workers read the persisted boundary.
    instance.define_singleton_method(:advance) { |**arguments| read(**arguments) }
    instance
  end
end

def next_request(root:, selection:, source:, path:, objective:)
  scope = { source: 'operator', repository: 'LegionIO/lex-mind-growth', base_revision: 'c' * 40,
            objective: objective, files: [{ path: path, sha256: sha(value: source) }] }
  checks = <<~RUBY
    RSpec.describe('retained feedback next task') do
      let(:repairer) do
        Class.new do
          include Legion::JSON::Helper
          include Legion::Extensions::MindGrowth::Helpers::RevisionFeedback
        end.new.tap do |instance|
          instance.instance_variable_set(:@parent, {})
          instance.instance_variable_set(:@feedback, { failed: ['next-check'] })
          instance.instance_variable_set(:@scope, {})
          instance.instance_variable_set(:@limits, { input_bytes: 131_072 })
        end
      end
      let(:input) { Legion::JSON.load(repairer.send(:feedback_input, context: { task: 'next' })) }
      it('carries the next repair marker') { expect(input[:followup_mark]).to eq('s2') }
      it('preserves the retained behavior') { expect(input[:revision_mark]).to eq('s1') }
      it('preserves the counterexample') { expect(input[:counterexample]).to eq(failed: ['next-check']) }
    end
  RUBY
  source_root = File.join(File.dirname(selection.fetch(:selected_manifest_path)), "generation-#{selection.fetch(:generation_id)}")
  request = { mode: 'baseline', source_layout: 'canonical', trial_id: 'retained-use-next', run_id: 'first',
              source_root: source_root, path: path, selected_baseline: selection.fetch(:reference) }
  { scope: Legion::JSON.dump(scope), spec: checks, prelude: "require 'legion/json/helper'\n" }.each do |name, bytes|
    filename = File.join(root, "#{name}.rb")
    File.write(filename, bytes)
    request[:"#{name}_path"] = filename
    request[:"#{name}_sha256"] = sha(value: bytes)
  end
  rows = (1..3).map do |index|
    native = "./spec/generated_spec.rb[1:#{index}]"
    { check_id: "next.#{index}", native_rspec_id: native, opaque_example_id: sha(value: Legion::JSON.dump([request[:spec_sha256], native])) }
  end
  mapping = { schema_version: 1, source_sha256: sha(value: source), spec_sha256: request[:spec_sha256], prelude_sha256: request[:prelude_sha256],
              verifier_sha256: request[:spec_sha256], case_manifest_sha256: request[:scope_sha256],
              required_example_count: 3, required_pending: 0, required_suite_errors: 0, required_checks: rows }
  bytes = Legion::JSON.dump(mapping)
  request[:suite_path] = File.join(root, 'suite.json')
  request[:suite_sha256] = sha(value: bytes)
  File.write(request[:suite_path], bytes)
  [request, scope]
end

def primary_review(root:, job:, contract:)
  profile = { extensions: { mind_growth: job.except(:canary, :local_verification) },
              codegen:    { self_generate: { validation: Legion::Settings.dig(:codegen, :self_generate, :validation) } } }
  path = File.join(root, 'primary-review-input.json')
  File.write(path, Legion::JSON.dump({ job: job, contract: contract, profile: profile }))
  script = File.expand_path('primary_review_child.rb', __dir__)
  output, error, status = Open3.capture3(RbConfig.ruby, script, path)
  raise "primary review child failed: #{output}\n#{error}" unless status.success?

  Legion::JSON.load(output.lines.last)
end

helpers = Legion::Extensions::MindGrowth::Helpers
summary = nil
Dir.mktmpdir('retained-prior-', Etc.systmpdir) do |prior_dir|
  prior_root = File.realpath(prior_dir)
  route = { provider: 'vllm', instance: 'fixture-instance', model: 'fixture-model' }
  validation = { syntax_check: true, run_specs: true, llm_review: true, review_k: 1,
                 review_models: [route.merge(maximum_attempts: 1, max_tokens: 2048)] }
  review_receipt = {
    passed: true, recommendation: 'approve',
    metadata: { request_id: 'upstream-fixture-review', routing: route, stop: { reason: 'end_turn' },
                output_limit: { requested_max_tokens: 2048, effective_max_tokens: 2048 }, tokens: { output: 32 } }
  }
  fixture = Legion::Settings.with_overlay(codegen: { self_generate: { validation: validation } }) do
    Legion::Extensions::MindGrowth::SpecSupport::ColdHandoffFixture.build(
      root: prior_root, worker_id: 'retained-use', review_receipt: review_receipt
    )
  end
  Legion::Settings.with_overlay(extensions: { mind_growth: fixture.manager_settings },
                                codegen:    { self_generate: { validation: validation } }) do
    adoption = helpers::LocalAdoption.new
    baseline = adoption.select(verification_id: fixture.v_b_id)
    raise "baseline selection failed: #{baseline.inspect}" unless baseline[:success]

    fixture.record_baseline!(selection: baseline)
    baseline_manifest = File.binread(fixture.baseline_manifest_path)
    worker = helpers::SuccessorWorker.new(root: prior_root)
    probe = cold_probe(worker: worker, fixture: fixture)
    raise "baseline invocation failed: #{probe.inspect}" unless probe.dig(:probe, :success)

    fixture.complete_successor!(baseline: probe)
    successor = adoption.select(verification_id: fixture.v_s_id)
    raise "successor selection failed: #{successor.inspect}" unless successor[:success]

    recovery = nil
    expected = %i[activation_recorded rolled_back original_behavior_restored]
    expected.each do |reason|
      recovery = worker.resume(selection: adoption.pending_selection)
      raise "cold recovery failed: #{recovery.inspect}" unless recovery[:success] && recovery[:reason] == reason
    end
    raise 'baseline archive changed during recovery' unless File.binread(fixture.baseline_manifest_path) == baseline_manifest

    enrollment = { trial_id: 'retained-use-prior', package_root: nil, package_sha256: nil, route: route }
    winner = helpers::SuccessorOutcome.new(root: prior_root).winner(parent: fixture.parent)
    raise "upstream fixture is not readable: #{winner.inspect}" unless winner[:success] && winner[:promotable]

    confirmation_boundary(root: prior_root, enrollment: enrollment, winner: winner.merge(parent: fixture.parent))
    Legion::Settings.with_overlay(extensions: { mind_growth: { local_verification: { enrollment: enrollment } } }) do
      retained = helpers::RetentionDecision.advance(root: prior_root, enrollment: enrollment, recovery: recovery)
      raise "retention failed: #{retained.inspect}" unless retained[:success] && retained[:decision] == 'retained'

      descriptor = helpers::RetainedRepairUse.parent_descriptor(root: prior_root)
      raise 'retained parent did not produce an authenticated descriptor' unless descriptor
      raise 'retained implementation was already loaded in the host' if helpers::LocalAdoption.loaded&.dig(:loaded)

      parent_selection = adoption.pending_selection
      authenticated = helpers::RetainedRepairUse.authenticate(root: prior_root)
      unless authenticated && authenticated[:snapshot][:reference] == parent_selection[:reference]
        raise 'retained decision could not authenticate its selected source'
      end

      path = fixture.class::FEEDBACK
      source = authenticated[:snapshot][:sources].fetch(path)
      statement = fixture.class::AFTER_FEEDBACK
      raise 'retained source did not contain its approved behavior' unless source.scan(statement).one?

      Dir.mktmpdir('retained-next-', Etc.systmpdir) do |next_dir|
        next_root = File.realpath(next_dir)
        objective = 'Carry the next repair marker while preserving the retained marker and counterexample.'
        request, scope = next_request(root: next_root, selection: parent_selection, source: source, path: path, objective: objective)
        package = File.join(next_root, 'package')
        FileUtils.mkdir_p(package)
        # Contract preparation is upstream of this consumer regression.
        contract = { trial_id: request[:trial_id], feature_set: descriptor[:feature_set],
                     weakness: { path: path }, limits: fixture.limits }
        manifest = File.join(package, 'manifest.json')
        File.write(manifest, Legion::JSON.dump(contract))
        next_enrollment = { trial_id: request[:trial_id], package_root: package,
                            package_sha256: Digest::SHA256.file(manifest).hexdigest, route: route }
        repair_scope = { path: path, source_sha256: sha(value: source), task: objective,
                         statements: [{ method: 'feedback_input', line: source.lines.index { |line| line.strip == statement } + 1,
                                        sha256: sha(value: statement) }] }
        policy = fixture.repair.merge(route).merge(scope: repair_scope)
        next_settings = {
          enabled: true, autonomous_build: true, base_path: next_root, canary: scope, canary_limits: fixture.limits,
          local_adoption: fixture.manager_settings.fetch(:local_adoption).merge(
            retained_parent: descriptor,
            source_scopes:   { context:  fixture.manager_settings.dig(:local_adoption, :source_scopes, :context),
                               feedback: request[:scope_sha256] }
          ),
          local_verification: { enabled: true, input_action: 'dispatch', request: request, repair: policy, enrollment: next_enrollment, successor: nil }
        }
        host_settings = next_settings.except(:canary, :local_verification).merge(local_verification: { enrollment: nil, successor: nil })
        Legion::Settings.with_overlay(extensions: { mind_growth: host_settings }) do
          helpers::SuccessorSettings.with_job(job: next_settings) do
            host_snapshot = helpers::LocalAdoption.new.snapshot(reference: descriptor[:reference], current: true)
            raise 'new-root host could not resolve its unloaded parent' unless host_snapshot == authenticated[:snapshot]
            raise 'host authentication loaded retained Ruby' if helpers::LocalAdoption.loaded&.dig(:loaded)

            invalid_policy = next_settings[:local_adoption].merge(retained_parent: descriptor.merge(source_set_sha256: 'f' * 64))
            Legion::Settings.with_overlay(extensions: { mind_growth: { local_adoption: nil } }) do
              Legion::Settings.with_overlay(extensions: { mind_growth: { local_adoption: invalid_policy } }) do
                invalid = helpers::LocalAdoption.new.snapshot(reference: descriptor[:reference], current: true)
                raise 'substituted retained parent was accepted' if invalid
              end
            end

            edit = { path: path, before: statement,
                     after: "data = context.merge(counterexample: @feedback, revision_mark: 's1', followup_mark: 's2')" }
            reply = { valid: true, data: { edits: [edit] }, raw: Legion::JSON.dump({ edits: [edit] }),
                      metadata: { request_id: 'retained-use-request', routing: route,
                                  output_limit: { requested_max_tokens: 2048, effective_max_tokens: 2048 },
                                  stop: { reason: 'end_turn' }, tokens: { output: 32 } } }
            calls = []
            router = Object.new
            router.define_singleton_method(:llm_connected?) { true }
            router.define_singleton_method(:llm_structured) do |**arguments|
              calls << arguments
              raise 'spent repair was sent twice' unless calls.one?

              reply
            end
            episode_worker = helpers::SuccessorWorker.new(root: next_root)
            episode_worker.define_singleton_method(:llm_connected?) { router.llm_connected? }
            episode_worker.define_singleton_method(:llm_structured) { |**arguments| router.llm_structured(**arguments) }
            first_tick = episode_worker.start_episode(selection: parent_selection)
            measured = first_tick[:verification]
            unless first_tick[:success] && measured && measured[:assessment_status].to_s == 'failed' && calls.empty?
              raise "native fresh episode did not start with its own A baseline: #{first_tick.inspect}"
            end

            second_tick = episode_worker.start_episode(selection: parent_selection)
            result = second_tick[:verification]
            unless second_tick[:success] && result && result[:status].to_s == 'revision_generated' && calls.one?
              raise "native fresh episode did not dispatch its A repair: #{second_tick.inspect}"
            end

            pids = [first_tick, second_tick].map { |tick| tick.dig(:episode_worker, :pid) }
            raise 'episode ticks reused the host or a worker' unless pids.uniq.size == 2 && pids.all? { |pid| pid.is_a?(Integer) && pid != Process.pid }
            raise 'fresh episode loaded retained code into its controller' if helpers::LocalAdoption.loaded&.dig(:loaded)
            raise 'cold child did not confirm its retained use' unless File.file?(File.join(prior_root, 'retention-use-confirmed.json'))

            parent = { kind: 'evaluation', id: measured.fetch(:evaluation_id) }
            replay = helpers::CandidateRepair.new(router: router).advance(parent: parent)
            raise "saved proposal did not resume: #{replay.inspect}" unless replay[:success] && replay[:status] == :revision_ready && calls.one?

            published = replay.fetch(:generation)
            raise 'replay rewrote the original invocation PID' unless published.dig(:binding, :input_mechanism, :prepare_verification_input, :pid) == pids.last
            raise 'artifact replay loaded the proposer into its controller' if helpers::LocalAdoption.loaded&.dig(:loaded)

            # ── Cold load of retained parent (before independent approval) ──
            require 'legion/extensions/mind_growth/helpers/canary'
            loaded = helpers::LocalAdoption.loaded
            unless loaded&.dig(:loaded) && loaded[:worker_store_path] == prior_root && loaded[:reference] == descriptor[:reference]
              raise 'ordinary next-root discovery did not load the exact retained parent'
            end

            proof = helpers::CandidateVerification.new.execution_evidence(**parent)
            raise 'next parent did not preserve the selected retained source' unless proof&.dig(:selected_baseline, :reference) == loaded[:reference]
            raise "unexpected native counts: #{proof[:counts].inspect}" unless proof[:counts] == { examples: 3, failures: 1, pending: 0 }

            measurement_pid = proof.dig(:execution, :stages, :specs, :evidence, :pid)
            raise 'baseline did not execute in a real Eval child' unless measurement_pid.is_a?(Integer) && measurement_pid != Process.pid

            delivered = Legion::JSON.load(calls.fetch(0).fetch(:messages).fetch(0).fetch(:content))
            raise 'retained effect did not reach the provider boundary' unless delivered[:revision_mark] == 's1'

            use = Legion::JSON.load(File.binread(File.join(prior_root, 'retention-use-confirmed.json')))
            raise 'use was not bound to the published repair' unless use[:next_repair_generation_id] == result[:generation_id] &&
                                                                     use[:retained_generation_id] == loaded[:generation_id] &&
                                                                     use[:next_root] == next_root && use[:native_request_id] == 'retained-use-request'
            raise 'invoked bytes differ from the retained source' unless use[:invocation_sha256] == sha(value: source)

            discarded = helpers::RetainedRepairUse.new
            discarded.capture_input do
              packet = helpers::Canary.new.verification_request_input(parent: parent, scope: repair_scope)
              packet.merge(input: "#{packet[:input]}\n")
            end
            discarded.observe_reply(reply: reply)
            raise 'discarded retained output earned use evidence' if discarded.evidence(proposal: published, next_root: next_root)

            raise 'baseline archive changed during retained use' unless File.binread(fixture.baseline_manifest_path) == baseline_manifest

            # ── Independent review and native adoption of approved child ──
            independent = primary_review(root: next_root, job: next_settings, contract: contract)
            raise 'primary review replaced the saved repair' unless independent[:generation_id] == published[:generation_id]
            raise 'primary review ran in a producer worker' if pids.include?(independent[:primary_pid])
            raise 'approved repair was not adopted' unless independent[:success] && independent.dig(:adoption, :success)

            child_ref = independent.dig(:adoption, :reference)
            raise 'selected child is the retained parent' if child_ref == loaded[:reference]
            raise 'child parent linkage broken' unless independent.dig(:transition, :parent_reference) == loaded[:reference]
            raise 'fresh job scope not used' unless independent[:scope_sha256] == next_settings.dig(:local_adoption, :source_scopes, :feedback)
            raise 'handoff not restart_required' unless independent.dig(:handoff, :status).to_s == 'restart_required'
            raise 'independent review loaded retained code' if independent[:proposer_loaded]
            raise 'host-process loaded receipt changed after child adoption' unless helpers::LocalAdoption.loaded == loaded

            raise 'baseline archive changed during approval' unless File.binread(fixture.baseline_manifest_path) == baseline_manifest

            summary = { use: use[:status], provider_calls: calls.size, delivered_revision: delivered[:revision_mark],
                        baseline_counts: proof[:counts], measurement_pid: measurement_pid, producer_pid: pids.last,
                        baseline_worker_pid: pids.first, host_pid: Process.pid,
                        next_generation: result[:generation_id], confirmed_generation: use[:next_repair_generation_id],
                        invoked_sha256: use[:invocation_sha256], retained_sha256: sha(value: source),
                        host_parent: host_snapshot[:reference], loaded_parent: loaded[:reference],
                        source_store: loaded[:worker_store_path], verification_root: next_root, independent_review: independent }
          end
        end
      end
    end
  end
end
puts Legion::JSON.dump(summary)
