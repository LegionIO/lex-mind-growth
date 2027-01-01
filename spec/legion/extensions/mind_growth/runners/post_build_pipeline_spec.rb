# frozen_string_literal: true

require 'support/phase_probe'

RSpec.describe 'Orchestrator full cycle with wire + test + activate' do
  let(:orchestrator) { Legion::Extensions::MindGrowth::Runners::Orchestrator }
  let(:proposer) { Legion::Extensions::MindGrowth::Runners::Proposer }

  before { proposer.instance_variable_get(:@proposal_store).set(nil) }

  include_context 'a demonstrated sensory phase'

  let(:proposal) do
    record = Legion::Extensions::MindGrowth::Helpers::ConceptProposal.new(
      name: 'lex-agentic-attention', module_name: 'AgenticAttention', category: :perception,
      description: 'Verify existing attention filter', runner_methods: [{ name: 'filter_signals' }]
    )
    record.transition!(:passing)
    proposer.persist_proposal(record)
    record
  end

  describe '.post_build_pipeline' do
    it 'requires a passing proposal and skips missing or unreviewed candidates' do
      expect(orchestrator.post_build_pipeline(proposal_id: 'missing')).to include(success: false, skipped: true, reason: 'proposal not found')
      proposal.transition!(:building)
      expect(orchestrator.post_build_pipeline(proposal_id: proposal.id)).to include(success: false, skipped: true, reason: /not in :passing/)
      expect(executions).to be_empty
    end

    it 'treats the expected phase as a constraint before wiring or measurement' do
      expect(Legion::Extensions::MindGrowth::Runners::Wirer).not_to receive(:wire_extension)
      %i[working_memory_integration unknown].each do |phase|
        result = orchestrator.post_build_pipeline(proposal_id: proposal.id, expected_phase: phase)
        expect(result).to include(activated: false, scope: :process, reason: :phase_not_registered, integration_test: include(skipped: true))
        expect(proposal.status).to eq(:passing)
      end
      expect(executions).to be_empty
    end

    it 'accepts the exact phase name without changing the registered target' do
      result = orchestrator.post_build_pipeline(proposal_id: proposal.id, expected_phase: 'sensory_processing')
      expect(result).to include(success: true, scope: :process, wire: include(phase: :sensory_processing))
      expect(executions).to eq([:sensory_processing])
    end

    it 'probes once then records activation in this process without restarting anything' do
      expect(orchestrator.log).to receive(:info).once.with(a_string_including("proposal_id=#{proposal.id}", 'phase=sensory_processing',
                                                                              'status=activated scope=process', 'duration_ms='))
      result = orchestrator.post_build_pipeline(proposal_id: proposal.id, unknown: :value)
      expect(result).to include(success: true, proposal_id: proposal.id, activated: true, scope: :process)
      expect(result[:wire]).to include(success: true, phase: :sensory_processing, fn: :filter_signals)
      expect(result[:integration_test]).to include(success: true, phase: :sensory_processing, valid_response: true)
      expect(proposal.status).to eq(:active)
      expect(orchestrator.post_build_pipeline(proposal_id: proposal.id)).to include(success: false, skipped: true)
      expect(executions).to eq([:sensory_processing])
    end

    it 'preserves local activation without claiming durability when the cache is unavailable' do
      persistence = Legion::Extensions::MindGrowth::Helpers::ProposalPersistence.new
      allow(persistence).to receive(:cache_connected?).and_return(false)
      allow(Legion::Extensions::MindGrowth::Helpers::ProposalPersistence).to receive(:new).and_return(persistence)
      expect(persistence).not_to receive(:cache_set)
      result = orchestrator.post_build_pipeline(proposal_id: proposal.id)
      expect(result).to include(success: true, activated: true, scope: :process)
      expect(result).not_to include(:persisted, :durable)
      expect(proposer.get_proposal_object(proposal.id).status).to eq(:active)
      expect(Legion::Extensions::MindGrowth::Helpers::ProposalStore.new(rehydrate: true).get(proposal.id)).to be_nil
    end

    it 'admits only one concurrent activation of a passing proposal in this process' do
      id = proposal.id
      entered = Queue.new
      release = Queue.new
      allocator.probe = lambda do |phase:, run:|
        if run
          entered << true
          raise 'activation timed out' unless release.pop(timeout: 5)
        end
        host_operation.call(phase: phase, run: run)
      end
      first = Thread.new { orchestrator.post_build_pipeline(proposal_id: id) }
      begin
        expect(entered.pop(timeout: 5)).to be(true)
        2.times do
          expect(orchestrator.post_build_pipeline(proposal_id: id)).to include(
            success: false, skipped: true, activated: false, reason: :activation_in_progress
          )
        end
      ensure
        release << true
        first.join
      end
      expect(first.value).to include(success: true, activated: true)
      expect(executions).to eq([:sensory_processing])
      expect(proposal.status).to eq(:active)
    end

    it 'leaves reviewed work pending while the host is unavailable or awaiting a real observation' do
      allocator.probe = nil
      expect(orchestrator.post_build_pipeline(proposal_id: proposal.id)).to include(
        success: false, activated: false, reason: :gaia_not_available, integration_test: include(skipped: true)
      )
      allocator.probe = ->(**) {}
      expect(orchestrator.post_build_pipeline(proposal_id: proposal.id)).to include(success: false, reason: :phase_not_registered)
      expect(proposal.status).to eq(:passing)
      expect(executions).to be_empty
      allocator.probe = host_operation
      expect(orchestrator.post_build_pipeline(proposal_id: proposal.id)).to include(success: true, activated: true)
    end

    it 'refuses an unsupported phase, another package, a different module or unverified methods' do
      [{ category: :cognition }, { name: 'lex-custom' }, { module_name: 'Custom' },
       { runner_methods: [] }, { runner_methods: ['filter_signals'] }, { runner_methods: [{ name: 'update' }] },
       { runner_methods: [{ name: 'filter_signals' }, { name: 'update' }] }].each do |change|
        candidate = Legion::Extensions::MindGrowth::Helpers::ConceptProposal.from_h(proposal.to_h.merge(change))
        proposer.persist_proposal(candidate)
        expect(orchestrator.post_build_pipeline(proposal_id: candidate.id)).to include(
          success: false, activated: false, reason: :phase_not_registered, integration_test: include(skipped: true)
        )
        expect(candidate.status).to eq(:passing)
      end
      expect(executions).to be_empty
    end

    it 'withholds activation when the host is replaced during the probe' do
      allocator.probe = lambda do |phase:, run:|
        value = host_operation.call(phase: phase, run: run)
        allocator.probe = nil if run
        value
      end
      expect(orchestrator.post_build_pipeline(proposal_id: proposal.id)).to include(success: false, activated: false, reason: :stale_registration)
      expect(proposal.status).to eq(:passing)
    end

    it 'does not replace a proposal removed from the store during measurement' do
      allocator.probe = lambda do |phase:, run:|
        proposer.instance_variable_get(:@proposal_store).set(Legion::Extensions::MindGrowth::Helpers::ProposalStore.new(rehydrate: false)) if run
        host_operation.call(phase: phase, run: run)
      end
      expect(orchestrator.post_build_pipeline(proposal_id: proposal.id)).to include(success: false, activated: false, reason: :stale_proposal)
      expect(proposal.status).to eq(:passing)
      expect(proposer.get_proposal_object(proposal.id)).to be_nil
    end

    it 'records a failed runner as degraded' do
      measurement[:success] = false
      expect(orchestrator.post_build_pipeline(proposal_id: proposal.id)).to include(success: false, activated: false, reason: :runner_failed)
      expect(proposal.status).to eq(:degraded)
      expect(executions.size).to eq(1)
    end

    it 'records a malformed result as degraded' do
      measurement.clear
      expect(orchestrator.post_build_pipeline(proposal_id: proposal.id)).to include(success: false, activated: false, reason: :invalid_response)
      expect(proposal.status).to eq(:degraded)
    end

    it 'propagates implementation errors and releases a failed activation claim' do
      allocator.probe = ->(**) { raise NoMethodError, 'unknown operation' }
      expect { orchestrator.post_build_pipeline(proposal_id: proposal.id) }.to raise_error(NoMethodError, /unknown operation/)
      allocator.probe = host_operation
      expect(orchestrator.post_build_pipeline(proposal_id: proposal.id)).to include(success: true, activated: true)
    end
  end
end
