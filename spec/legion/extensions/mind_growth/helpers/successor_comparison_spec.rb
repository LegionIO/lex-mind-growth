# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'legion/extensions/mind_growth/helpers/successor_comparison'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::SuccessorComparison do
  let(:helpers) { Legion::Extensions::MindGrowth::Helpers }
  let(:parent) { { kind: 'evaluation', id: 'a' * 64, record_sha256: 'b' * 64 } }
  let(:selected) { { worker_id: 'selected', generation_id: 'c' * 64, selection_id: 'd' * 64, manifest_sha256: 'e' * 64 } }
  let(:request) { { mode: 'baseline', path: 'target.rb', run_id: 'template', source_root: '/template' } }
  let(:controls) do
    %w[first second third].map do |id|
      { case_id: id, source_file: { path: File.join(@root, id), sha256: Digest::SHA256.hexdigest(id) } }
    end
  end
  let(:policy) { { request: request, repair: { provider: 'local', model: 'unit' }, cases: controls } }
  let(:driver) { described_class.new(root: @root, policy: policy, parent: parent) }

  around do |example|
    Dir.mktmpdir('successor-comparison') do |dir|
      @root = File.realpath(dir)
      Legion::Settings.with_overlay(extensions: { mind_growth: { base_path: @root } }) { example.run }
    end
  end

  it 'refuses a missing native parent before assigning arms or collecting proposals' do
    expect(driver.arm(role: :g1)).to include(success: false, reason: :invalid_comparison_parent)
    expect(driver.arm(role: :unchanged)).to include(success: false, reason: :invalid_comparison_role)
    expect(driver.compare(proposals: {})).to include(success: false, reason: :invalid_comparison_proposals)
    expect(Dir.children(@root)).to be_empty
  end

  context 'with isolated parent and case measurement boundaries' do
    let(:proof) do
      parent.merge(request: request.merge(run_id: 'derived', source_root: '/selected', selected_baseline: selected),
                   repair: policy[:repair], sources: { 'target.rb' => 'common target' }, limits: { output_tokens: 100 })
    end

    before do
      attempt = helpers::CheckComparisonAttempt.new
      allow(attempt).to receive(:authenticated_parent).with(reference: parent).and_return(proof)
      allow(attempt).to receive(:proposer_baseline).with(parent: proof).and_return(reference: nil)
      allow(helpers::CheckComparisonAttempt).to receive(:new).and_return(attempt)
      baseline = instance_double(helpers::ComparisonBaseline)
      allow(helpers::ComparisonBaseline).to receive(:new).with(root: @root, parent: parent).and_return(baseline)
      allow(baseline).to receive(:prepare) do |control:|
        digest = control[:source_file][:sha256]
        { success: true, reference: { kind: 'comparison_baseline', case_id: control[:case_id], id: digest, parent: parent },
          raw_source_sha256: digest, common_pins: attempt.common_pins(parent: proof), reset_sha256: attempt.reset_sha256(parent: proof),
          prior_positive_check_ids: ['retained'] }
      end
    end

    it 'retains opaque arms, common pins, case identity and separate stores across cold ticks' do
      first = driver.arm(role: :g0)
      cold = described_class.new(root: @root, policy: policy, parent: parent)
      second = cold.arm(role: :g1)
      expect(cold.arm(role: :g0)).to eq(first)
      expect(first[:enrollment].keys.sort).to eq(helpers::CheckComparisonAttempt::ENROLLMENT_FIELDS)
      expect(first[:enrollment]).to include(case_id: 'first', selected_reference: nil, parent: parent)
      expect(second[:enrollment]).to include(selected_reference: selected)
      expect(first[:enrollment].except(:arm_id, :selected_reference)).to eq(second[:enrollment].except(:arm_id, :selected_reference))
      expect(first[:store]).not_to eq(second[:store])
      expect([first, second].all? { |arm| File.directory?(arm[:store]) && File.stat(arm[:store]).mode.nobits?(0o077) }).to be(true)
      trial = Legion::Extensions::Eval::Helpers::ComparisonStore.read_only(root: File.join(@root, 'comparison-private')).read(name: 'trial.json')[:payload]
      expect(trial[:arms].uniq.size).to eq(3)
      expect(trial[:order].each_slice(3).map { |row| row.map { |item| item[:arm_id] } }).to eq(Array.new(3) { |index| trial[:arms].rotate(index) })
      expect(trial[:cases].map { |row| row[:raw_source_sha256] }).to eq(controls.map { |row| row[:source_file][:sha256] })
    end

    it 'does not reroll arms for changed controls or create evidence for missing generations' do
      expect(driver.arm(role: :g1)).to include(success: true)
      expect(driver.compare(proposals: { g0: {}, g1: {} })).to include(success: false, reason: :invalid_comparison_proposal)
      controls.reverse!
      expect(driver.arm(role: :g0)).to include(success: false, reason: 'comparison_enrollment_changed')
      expect(File.exist?(File.join(@root, 'recursion-evidence.json'))).to be(false)
    end

    context 'with two admitted B requests' do
      let(:source) { "module Example\n  def transform(input)\n    item = input.strip\n    item.size\n  end\nend\n" }
      let(:scope) do
        { path: 'target.rb', source_sha256: sha(source), task: 'Preserve input',
          statements: [{ method: 'transform', line: 4, sha256: sha('item.size') }],
          local_context: { span: { first_line: 2, last_line: 5 }, structural_symbol_keys: true } }
      end
      let(:facts) do
        point = helpers::CandidateRepairScope.new.descriptors(sources: { 'target.rb' => source }, scope: scope).first
        helpers::PermittedLocalContext.new.build(source: source, path: 'target.rb', source_sha256: sha(source),
                                                 method_name: 'transform', statement: point[:statement], input_byte_limit: 4096, **scope[:local_context])
      end
      let(:inputs) do
        { g0: { statement: 'item.size', retained_checks: %w[one two] },
          g1: { statement: 'item.size', retained_checks: %w[one two], context: ['item = input.strip'] } }
      end
      let(:pair) do
        %i[g0 g1].to_h do |role|
          arm = driver.arm(role: role).fetch(:enrollment).fetch(:arm_id)
          reference = { kind: 'repair_generation', arm_id: arm, parent: parent, generation_id: sha(arm),
                        admission_sha256: sha("admit-#{arm}"), artifact_sha256: sha("propose-#{arm}") }
          [role, { reference: reference, request_id: "request-#{arm}", candidate_sha256: sha("source-#{arm}"),
                   input_sha256: sha(Legion::JSON.dump(inputs[role])) }]
        end
      end

      def sha(text) = Digest::SHA256.hexdigest(text)

      def unit_native_metadata_for(role:)
        return @native_metadata_per_role[role] if @native_metadata_per_role&.key?(role)

        { request_id: "unit-#{role}",
          routing: { provider: 'local', instance: 'local-one', model: 'unit', model_revision: 'build-3' },
          output_limit: { requested_max_tokens: 8192, effective_max_tokens: 8192 },
          tokens: { output: 32 }, stop: { reason: 'end_turn' } }
      end

      def admission(role:, proposal:)
        input = proposal[:input_sha256]
        mechanism = {
          location_input:          { input_sha256: sha('state'), output_sha256: input, sha256: sha(role.to_s) },
          request_input:           { output_sha256: input, sha256: sha('builder') },
          feedback_input:          { sha256: sha('feedback'), direct_grade: parent[:id], feedback_digest: parent[:id],
                            feedback_sha256: sha('checks'), external_feedback_sha256: sha('checks') },
          permitted_local_context: { facts_sha256: sha(Legion::JSON.dump(facts)) }
        }
        { comparison_input: Legion::JSON.dump(inputs[role]), input_sha256: input, input_mechanism: mechanism,
          parent: parent, instructions_sha256: sha('instructions'),
          comparison_execution: { producer_pid: role == :g1 ? 2 : 1, loaded: { reference: role == :g1 ? selected : nil } } }
      end

      before do
        @native_metadata_per_role = {}
        proof.merge!(sources: { 'target.rb' => source }, limits: { input_bytes: 4096 }, repair: policy[:repair].merge(scope: scope))
        reader = instance_double(helpers::CheckComparisonExecutionReader)
        allow(helpers::CheckComparisonExecutionReader).to receive(:new).and_return(reader)
        allow(reader).to receive(:proposal) do |reference:, **, &block|
          role, proposal = pair.find { |_, row| row[:reference] == reference }
          block.call(admission(role: role, proposal: proposal), unit_native_metadata_for(role: role))
          { proof: proposal.slice(:request_id, :input_sha256).merge(implementation_sha256: proposal[:candidate_sha256]) }
        end
        expect(helpers::TransferRepair).not_to receive(:new)
      end

      it 'preserves an identical-edit tie without review, scoring or transfer calls' do
        pair[:g1][:candidate_sha256] = pair[:g0][:candidate_sha256]
        comparison = driver.compare(proposals: pair)
        expect(comparison).to include(status: 'tie', reason: :identical_proposals)
        result = helpers::SuccessorOutcome.new(root: @root).record(comparison: comparison, proposals: pair, parent: parent)
        expect(result).to include(status: :tie, reason: :identical_proposals, promotable: false)
        expect(File.exist?(File.join(@root, 'comparison/plan.json'))).to be(false)
      end

      it 'rejects a change in metadata alone rather than crediting a different digest' do
        inputs[:g1] = inputs[:g0].merge(label: 'successor')
        expect(driver.compare(proposals: pair)).to include(success: false, reason: :noncausal_comparison_input)
      end

      it 'rejects a relevant context addition that dropped a passing obligation' do
        inputs[:g1][:retained_checks] = ['one']
        expect(driver.compare(proposals: pair)).to include(success: false, reason: :comparison_obligations_changed)
      end

      context 'when feedback is inherited and the latest context edit has an approved parent' do
        let(:retained) { selected.merge(generation_id: 'f' * 64, selection_id: '1' * 64, manifest_sha256: '2' * 64) }

        before do
          features = helpers::ApprovedSourceSet.features(feature_set: 'mind_growth_context_v3')
          context_path = features.fetch('context')[:path]
          feedback_path = features.fetch('feedback')[:path]
          before_digests = { context_path => sha('prior-context'), feedback_path => sha('retained-feedback') }
          proof[:selected_baseline] = {
            feature_set:    'mind_growth_context_v3',
            source_digests: before_digests.merge(context_path => sha('next-context')),
            authorities:    {
              feedback_path => { kind: 'verified', verification_id: '3' * 64 },
              context_path  => { kind: 'verified', verification_id: '4' * 64 }
            }
          }
          allow(helpers::CheckComparisonAttempt.new).to receive(:proposer_baseline).with(parent: proof)
                                                                                   .and_return(reference: retained, source_digests: before_digests)
          allow(self).to receive(:admission).and_wrap_original do |original, **arguments|
            binding = original.call(**arguments)
            role = arguments.fetch(:role)
            binding[:comparison_execution][:loaded][:reference] = retained if role == :g0
            binding[:input_mechanism][:location_input].merge!(sha256: sha('location'), input_sha256: sha("state-#{role}"))
            binding
          end
        end

        it 'enrolls the immediate parent and uses the newly changed role for the causal comparison' do
          expect(driver.arm(role: :g0).dig(:enrollment, :selected_reference)).to eq(retained)
          pair[:g1][:candidate_sha256] = pair[:g0][:candidate_sha256]
          expect(driver.compare(proposals: pair)).to include(status: 'tie', reason: :identical_proposals)
        end
      end

      it 'cannot enter C on one successful review and one hold even after a cold tick' do
        verifier = instance_double(helpers::CandidateVerification)
        allow(helpers::CandidateVerification).to receive(:new).and_return(verifier)
        allow(verifier).to receive(:qualify_comparison) do |reference:, **|
          if reference == pair[:g0][:reference]
            { success: true, approved: true, qualified: true, verification_id: sha('review') }
          else
            { success: false, approved: false, qualified: true, reason: :independent_review_not_approved }
          end
        end
        expect(driver.compare(proposals: pair)).to include(status: 'pending', verification_id: sha('review'))
        cold = described_class.new(root: @root, policy: policy, parent: parent)
        rejected = cold.compare(proposals: pair)
        expect(rejected).to include(success: false, reason: :independent_review_not_approved)
        expect(rejected.dig(:qualification_results, :g0)).to include(qualified: true, approved: true, verification_id: sha('review'))
        expect(rejected.dig(:qualification_results, :g1)).to include(qualified: true, approved: false)
        expect(File.exist?(File.join(@root, 'comparison/plan.json'))).to be(false)
      end

      it 'leaves the other arm unobserved when the first review does not return' do
        verifier = instance_double(helpers::CandidateVerification)
        allow(helpers::CandidateVerification).to receive(:new).and_return(verifier)
        expect(verifier).to receive(:qualify_comparison).once.and_return(success: false, status: :held, reason: :review_already_attempted)

        assessment = driver.compare(proposals: pair)
        expect(assessment.dig(:qualification_results, :g0)).to include(status: :held, reason: :review_already_attempted)
        expect(assessment.dig(:qualification_results, :g1)).to eq(status: 'unobserved')
      end

      it 'rejects proposals with differing effective output ceilings and same requested cap' do
        @native_metadata_per_role[:g1] = {
          request_id: 'unit-g1', routing: { provider: 'local', instance: 'local-one', model: 'unit', model_revision: 'build-3' },
          output_limit: { requested_max_tokens: 8192, effective_max_tokens: 4096 },
          tokens: { output: 32 }, stop: { reason: 'end_turn' }
        }
        expect(driver.compare(proposals: pair)).to include(success: false, reason: :comparison_output_limit_mismatch)
        expect(File.exist?(File.join(@root, 'comparison/plan.json'))).to be(false)
      end

      it 'rejects proposals with differing observed provider or model route' do
        @native_metadata_per_role[:g1] = {
          request_id: 'unit-g1', routing: { provider: 'other-provider', instance: 'local-one', model: 'unit', model_revision: 'build-3' },
          output_limit: { requested_max_tokens: 8192, effective_max_tokens: 8192 },
          tokens: { output: 32 }, stop: { reason: 'end_turn' }
        }
        expect(driver.compare(proposals: pair)).to include(success: false, reason: :comparison_route_mismatch)
        expect(File.exist?(File.join(@root, 'comparison/plan.json'))).to be(false)
      end

      it 'does not credit a matching model name after a revision change or with missing deployment evidence' do
        metadata = unit_native_metadata_for(role: :g1)
        @native_metadata_per_role[:g1] = metadata
        metadata[:routing][:model_revision] = 'build-4'
        expect(driver.compare(proposals: pair)).to include(success: false, reason: :comparison_revision_mismatch)
        metadata[:routing].delete(:model_revision)
        missing_revision = driver.compare(proposals: pair)
        expect(missing_revision).to include(success: false, reason: :comparison_revision_unavailable)
        expect(File.exist?(File.join(@root, 'comparison/plan.json'))).to be(false)
        expect(File.exist?(File.join(@root, 'comparison/scorecard.json'))).to be(false)
        expect(File.exist?(File.join(@root, 'comparison/decision.json'))).to be(false)
        metadata[:routing][:instance] = nil
        expect(driver.compare(proposals: pair)).to include(success: false, reason: :unbound_comparison_controls)
      end

      it 'rejects proposals when native control evidence is absent on either arm' do
        @native_metadata_per_role[:g0] = nil
        expect(driver.compare(proposals: pair)).to include(success: false, reason: :unbound_comparison_controls)
      end
    end
  end
end
