# frozen_string_literal: true

require 'tmpdir'

RSpec.describe Legion::Extensions::MindGrowth::Runners::Orchestrator do
  subject(:orchestrator) { described_class }

  let(:proposer) { Legion::Extensions::MindGrowth::Runners::Proposer }
  let(:governance) { Legion::Extensions::MindGrowth::Runners::Governance }
  let(:low_risk_inventory) do
    %i[attention global_workspace working_memory consciousness prediction free_energy
       predictive_coding belief_revision active_inference error_monitoring intuition dual_process
       inhibition executive_function cognitive_control emotion somatic_marker interoception
       appraisal embodied_simulation episodic_buffer cognitive_load]
  end

  let(:growth) { { autonomous_build: true, base_path: @build_root } }

  around do |example|
    Dir.mktmpdir('mind-growth-build', Etc.systmpdir) do |directory|
      @build_root = File.realpath(directory)
      Legion::Settings.with_overlay(extensions: { mind_growth: growth }) { example.run }
    end
  end

  before do
    Legion::Extensions::MindGrowth::Runners::Proposer.instance_variable_get(:@proposal_store).set(nil)
    stub_const('Legion::Extensions::Agentic::Self::Metacognition::Helpers::Constants::SUBSYSTEMS', [:attention])
    governance.instance_variable_get(:@votes_store).set({})
    stub_const('Legion::Extensions::Codegen::Runners::Generate', Module.new)
    allow(Legion::Extensions::Codegen::Runners::Generate).to receive(:scaffold_extension) do |base_path:, **|
      File.write(File.join(base_path, 'generated.rb'), '# generated scaffold')
      { success: false, error: 'fixture stops after writing the scaffold' }
    end
  end

  def approved_proposal(category:, score: 0.95)
    result = proposer.propose_concept(name: "lex-#{category}-test", category: category, enrich: false)
    id = result[:proposal][:id]
    scores = Legion::Extensions::MindGrowth::Helpers::Constants::EVALUATION_DIMENSIONS.to_h { |dimension| [dimension, score] }
    proposer.evaluate_proposal(proposal_id: id, scores: scores)
    proposer.get_proposal_object(id)
  end

  describe '.run_growth_cycle' do
    it 'does no work after opt-in is revoked, even with a top-level opt-in and force' do
      growth[:autonomous_build] = false
      expect(proposer).not_to receive(:propose_concept)
      Legion::Settings.with_overlay(mind_growth: { autonomous_build: true, base_path: @build_root }) do
        expect(orchestrator.run_growth_cycle(force: true)).to include(success: false, error: :autonomous_build_disabled)
      end
    end

    it 'does not swallow programming errors' do
      allow(proposer).to receive(:propose_concept).and_raise(NoMethodError, 'missing dependency')
      expect { orchestrator.run_growth_cycle }.to raise_error(NoMethodError, /missing dependency/)
    end

    it 'uses the configured maximum unless the caller supplies a count' do
      growth[:proposals] = { max_proposals: 1 }
      allow(orchestrator).to receive(:propose_from_priorities).and_return([])

      orchestrator.run_growth_cycle(existing_extensions: [:attention])
      orchestrator.run_growth_cycle(existing_extensions: [:attention], max_proposals: 2)
      expect(orchestrator).to have_received(:propose_from_priorities).with(anything, 1).once
      expect(orchestrator).to have_received(:propose_from_priorities).with(anything, 2).once
    end

    it 'refuses an unavailable inventory without creating proposals, even when forced' do
      hide_const('Legion::Extensions::Agentic::Self::Metacognition::Helpers::Constants::SUBSYSTEMS')

      result = orchestrator.run_growth_cycle(force: true)

      expect(result).to include(success: false, error: 'extension inventory is empty')
      expect(Legion::Extensions::MindGrowth::Runners::Proposer.list_proposals[:proposals]).to be_empty
    end

    it 'refuses an explicitly empty inventory without creating proposals' do
      expect(orchestrator.log).to receive(:warn).with(a_string_including('operation=run_growth_cycle', 'extension inventory is empty', 'duration_ms='))
      result = orchestrator.run_growth_cycle(existing_extensions: [], force: true)

      expect(result).to include(success: false, error: 'extension inventory is empty')
      expect(Legion::Extensions::MindGrowth::Runners::Proposer.list_proposals[:proposals]).to be_empty
    end

    it 'returns success: true with a trace' do
      result = orchestrator.run_growth_cycle
      expect(result[:success]).to be true
      expect(result[:trace]).to be_a(Hash)
    end

    it 'trace includes started_at and completed_at' do
      result = orchestrator.run_growth_cycle
      expect(result[:trace][:started_at]).to be_a(Time)
      expect(result[:trace][:completed_at]).to be_a(Time)
    end

    it 'trace includes duration_ms' do
      result = orchestrator.run_growth_cycle
      expect(result[:trace][:duration_ms]).to be_a(Integer)
      expect(result[:trace][:duration_ms]).to be >= 0
    end

    it 'trace has analyze, propose, evaluate, and build steps' do
      result = orchestrator.run_growth_cycle
      step_names = result[:trace][:steps].map { |s| s[:step] }
      expect(step_names).to include(:analyze, :propose, :evaluate, :build)
    end

    it 'creates proposals from gap analysis' do
      result = orchestrator.run_growth_cycle
      propose_step = result[:trace][:steps].find { |s| s[:step] == :propose }
      expect(propose_step[:count]).to be > 0
    end

    it 'evaluates proposals' do
      result = orchestrator.run_growth_cycle
      eval_step = result[:trace][:steps].find { |s| s[:step] == :evaluate }
      expect(eval_step[:evaluated]).to be > 0
    end

    it 'does not let force bypass mandatory build verification for low-risk proposals' do
      result = orchestrator.run_growth_cycle(existing_extensions: low_risk_inventory, force: true)
      build_step = result[:trace][:steps].find { |s| s[:step] == :build }
      expect(build_step[:attempted]).to eq(1)
      expect(result[:success]).to be(false)
      expect(build_step[:failed]).to eq(1)
      expect(File.exist?(File.join(@build_root, 'generated.rb'))).to be(false)
    end

    it 'respects max_proposals parameter' do
      result = orchestrator.run_growth_cycle(max_proposals: 1)
      propose_step = result[:trace][:steps].find { |s| s[:step] == :propose }
      expect(propose_step[:count]).to eq(1)
    end

    it 'accepts existing_extensions parameter' do
      exts = %i[memory emotion prediction trust consent identity]
      result = orchestrator.run_growth_cycle(existing_extensions: exts, max_proposals: 1)
      expect(result[:success]).to be true
    end

    it 'accepts an explicit path inside the configured build root' do
      result = orchestrator.run_growth_cycle(max_proposals: 1, base_path: @build_root)
      expect(result[:success]).to be true
    end

    it 'reports scaffold failures instead of successful builds' do
      result = orchestrator.run_growth_cycle(existing_extensions: low_risk_inventory, force: true)
      build_step = result[:trace][:steps].find { |s| s[:step] == :build }
      expect(build_step).to include(attempted: 1, succeeded: 0, failed: 1)
    end

    it 'assigns categories to proposals based on requirement mapping' do
      result = orchestrator.run_growth_cycle(max_proposals: 1)
      proposal_step = result[:trace][:steps].find { |s| s[:step] == :propose }
      proposal_id = proposal_step[:proposals].first
      proposal = Legion::Extensions::MindGrowth::Runners::Proposer.get_proposal_object(proposal_id)
      expected_cats = Legion::Extensions::MindGrowth::Helpers::Constants::CATEGORIES
      expect(expected_cats).to include(proposal.category)
    end

    context 'when all extensions are covered' do
      it 'returns failure when no priorities found' do
        # Provide all extensions needed by all models to eliminate gaps
        all_exts = %i[
          attention global_workspace broadcasting working_memory consciousness
          prediction free_energy predictive_coding belief_revision active_inference error_monitoring
          intuition dual_process inhibition executive_function cognitive_control
          emotion somatic_marker interoception appraisal embodied_simulation
          episodic_buffer cognitive_load
        ]
        result = orchestrator.run_growth_cycle(existing_extensions: all_exts)
        expect(result[:success]).to be false
        expect(result[:error]).to include('no priorities')
      end
    end

    context 'auto-approve governance gate' do
      it 'holds proposals with default scores for governance review' do
        result = orchestrator.run_growth_cycle(max_proposals: 1)
        build_step = result[:trace][:steps].find { |s| s[:step] == :build }
        expect(build_step[:held]).to be > 0
        expect(build_step[:attempted]).to eq(0)
      end

      it 'reports the risk decision that holds the proposal' do
        result = orchestrator.run_growth_cycle(max_proposals: 1)
        build_step = result[:trace][:steps].find { |s| s[:step] == :build }
        expect(build_step[:decisions].first).to include(reason: :governance, risk: include(recommendation: :governance))
      end

      it 'still succeeds when proposals are held' do
        result = orchestrator.run_growth_cycle(max_proposals: 1)
        expect(result[:success]).to be true
      end

      it 'evaluate step tracks auto_approved and held_for_review counts' do
        result = orchestrator.run_growth_cycle(max_proposals: 1)
        eval_step = result[:trace][:steps].find { |s| s[:step] == :evaluate }
        expect(eval_step).to have_key(:auto_approved)
        expect(eval_step).to have_key(:held_for_review)
        # Default 0.7 scores: none auto-approved, all held
        expect(eval_step[:auto_approved]).to eq(0)
        expect(eval_step[:held_for_review]).to be > 0
      end

      it 'does not let force bypass a governance decision' do
        result = orchestrator.run_growth_cycle(max_proposals: 1, force: true)
        build_step = result[:trace][:steps].find { |s| s[:step] == :build }
        expect(build_step).to include(attempted: 0, held: 1)
        expect(Dir.children(@build_root)).to be_empty
      end
    end
  end

  describe '.build_autonomous_proposals' do
    [nil, false, 'true'].each do |setting|
      it "requires boolean opt-in, not #{setting.inspect}, even when forced" do
        proposal = approved_proposal(category: :communication)
        growth[:autonomous_build] = setting

        result = orchestrator.build_autonomous_proposals(proposal_ids: [proposal.id], force: true)

        expect(result).to include(success: false, error: :autonomous_build_disabled, builds: [])
        expect(proposal.status).to eq(:approved)
        expect(Dir.children(@build_root)).to be_empty
      end
    end

    it 'does not substitute a request path for missing configuration' do
      proposal = approved_proposal(category: :communication)
      growth[:base_path] = nil

      result = orchestrator.build_autonomous_proposals(proposal_ids: [proposal.id], base_path: @build_root, force: true)

      expect(result).to include(success: false, error: :base_path_required)
      expect(proposal.status).to eq(:approved)
      expect(Dir.children(@build_root)).to be_empty
    end

    it 'rejects paths inside the daemon repository, including symlinks' do
      proposal = approved_proposal(category: :communication)
      link = File.join(@build_root, 'daemon')
      File.symlink(Dir.pwd, link)
      growth[:base_path] = link

      result = orchestrator.build_autonomous_proposals(proposal_ids: [proposal.id], force: true)

      expect(result).to include(success: false, error: :base_path_in_working_tree)
      expect(proposal.status).to eq(:approved)
      expect(Dir.children(@build_root)).to eq(['daemon'])
    end

    it 'rejects a sibling of the daemon directory inside the same working tree' do
      proposal = approved_proposal(category: :communication)
      allow(Pathname).to receive(:pwd).and_return(Pathname.new(File.join(Dir.pwd, 'lib')))
      growth[:base_path] = File.join(Dir.pwd, 'spec')

      result = orchestrator.build_autonomous_proposals(proposal_ids: [proposal.id], force: true)

      expect(result).to include(success: false, error: :base_path_in_working_tree)
      expect(proposal.status).to eq(:approved)
    end

    it 'rejects symlinks escaping the configured build root' do
      proposal = approved_proposal(category: :communication)
      Dir.mktmpdir('mind-growth-other', Etc.systmpdir) do |other|
        link = File.join(@build_root, 'outside')
        File.symlink(other, link)
        result = orchestrator.build_autonomous_proposals(proposal_ids: [proposal.id], base_path: link, force: true)

        expect(result).to include(success: false, error: :invalid_base_path)
        expect(Dir.children(other)).to be_empty
      end
      expect(proposal.status).to eq(:approved)
    end

    it 'holds low scores and still requires strict owner verification after force' do
      proposal = approved_proposal(category: :communication, score: 0.7)
      held = orchestrator.build_autonomous_proposals(proposal_ids: [proposal.id])
      expect(held[:held]).to contain_exactly(include(proposal_id: proposal.id, reason: :score_threshold))
      expect(Dir.children(@build_root)).to be_empty

      built = orchestrator.build_autonomous_proposals(proposal_ids: [proposal.id], force: true)
      expect(built[:success]).to be(false)
      expect(built[:builds].first[:proposal][:status]).to eq(:approved)
      expect(File.exist?(File.join(@build_root, 'generated.rb'))).to be(false)
    end

    it 'requires governance quorum for medium risk even at high scores and with force' do
      proposal = approved_proposal(category: :cognition)
      held = orchestrator.build_autonomous_proposals(proposal_ids: [proposal.id], force: true)
      expect(held[:held]).to contain_exactly(include(reason: :governance))
      expect(Dir.children(@build_root)).to be_empty

      3.times { |index| governance.vote_on_proposal(proposal_id: proposal.id, vote: :approve, agent_id: "agent-#{index}") }
      built = orchestrator.build_autonomous_proposals(proposal_ids: [proposal.id])
      expect(built[:success]).to be(false)
      expect(built[:builds].first[:proposal][:status]).to eq(:approved)
      expect(File.exist?(File.join(@build_root, 'generated.rb'))).to be(false)
    end

    it 'honors rejected governance votes even for low-risk proposals' do
      proposal = approved_proposal(category: :communication)
      3.times { |index| governance.vote_on_proposal(proposal_id: proposal.id, vote: :reject, agent_id: "agent-#{index}") }

      result = orchestrator.build_autonomous_proposals(proposal_ids: [proposal.id], force: true)

      expect(result[:held]).to contain_exactly(include(reason: :governance_rejected))
      expect(proposal.status).to eq(:approved)
      expect(Dir.children(@build_root)).to be_empty
    end

    it 'leaves high-risk proposals for explicit human action regardless of quorum and force' do
      proposal = approved_proposal(category: :safety)
      3.times { |index| governance.vote_on_proposal(proposal_id: proposal.id, vote: :approve, agent_id: "agent-#{index}") }

      result = orchestrator.build_autonomous_proposals(proposal_ids: [proposal.id], force: true)

      expect(result[:held]).to contain_exactly(include(reason: :human_required))
      expect(proposal.status).to eq(:approved)
      expect(Dir.children(@build_root)).to be_empty
    end

    it 'blocks critical risk without letting force override the risk owner' do
      proposal = approved_proposal(category: :communication)
      allow(Legion::Extensions::MindGrowth::Runners::RiskAssessor).to receive(:assess_risk)
        .with(proposal_id: proposal.id).and_return(success: true, risk_tier: :critical, recommendation: :blocked)

      result = orchestrator.build_autonomous_proposals(proposal_ids: [proposal.id], force: true)

      expect(result[:held]).to contain_exactly(include(reason: :blocked))
      expect(proposal.status).to eq(:approved)
      expect(Dir.children(@build_root)).to be_empty
    end

    it 'fails closed when risk cannot be assessed' do
      proposal = approved_proposal(category: :communication)
      allow(Legion::Extensions::MindGrowth::Runners::RiskAssessor).to receive(:assess_risk)
        .with(proposal_id: proposal.id).and_return(success: false, error: :unavailable)

      result = orchestrator.build_autonomous_proposals(proposal_ids: [proposal.id], force: true)

      expect(result[:held]).to contain_exactly(include(reason: :risk_assessment_failed))
      expect(proposal.status).to eq(:approved)
      expect(Dir.children(@build_root)).to be_empty
    end
  end

  it 'leaves a successful unattended build unwired and refuses explicit activation without a registered target' do
    allow(Legion::Extensions::MindGrowth::Runners::Builder).to receive(:build_extension) do |proposal_id:, **|
      proposal = proposer.get_proposal_object(proposal_id)
      proposal.transition!(:passing)
      proposer.persist_proposal(proposal)
      { success: true, proposal: proposal.to_h }
    end
    expect(Legion::Extensions::MindGrowth::Runners::Wirer).not_to receive(:wire_extension)
    expect(Legion::Extensions::MindGrowth::Runners::IntegrationTester).not_to receive(:test_extension_in_tick)

    result = orchestrator.run_growth_cycle(existing_extensions: low_risk_inventory, force: true)
    proposal_id = result[:trace][:steps].find { |step| step[:step] == :propose }[:proposals].first
    expect(result[:success]).to be true
    expect(proposer.get_proposal_object(proposal_id).status).to eq(:passing)
    expect(orchestrator.post_build_pipeline(proposal_id: proposal_id)).to include(success: false, activated: false, reason: :gaia_not_available)
    expect(proposer.get_proposal_object(proposal_id).status).to eq(:passing)
  end

  describe '.growth_status' do
    it 'keeps recorded history visible while a separate enrollment is invalid, without writing status artifacts' do
      state = { hold: { reason: 'continuation_rejected', reference: { kind: 'verification', id: 'a' * 64, record_sha256: 'b' * 64 } },
                history: [], inputs: {}, candidates: 0, reserved: nil }
      path = File.join(@build_root, 'growth-scheduler.json')
      bytes = Legion::JSON.dump(state)
      File.binwrite(path, bytes)
      before = Dir.children(@build_root)
      policy = { local_verification: { enrollment: { trial_id: 'missing-enrollment' } } }
      Legion::Settings.with_overlay(extensions: { mind_growth: policy }) do
        status = orchestrator.growth_status
        expect(status[:reactor]).to include(available: true, trials: [], scheduler: include(reserved: nil))
        expect(status[:enrollment]).to include(status: :held, reason: :invalid_successor_enrollment)
      end
      expect(File.binread(path)).to eq(bytes)
      expect(Dir.children(@build_root)).to eq(before)
    end

    it 'returns success: true' do
      result = orchestrator.growth_status
      expect(result[:success]).to be true
    end

    it 'includes proposal stats' do
      result = orchestrator.growth_status
      expect(result[:proposals]).to be_a(Hash)
    end

    it 'includes coverage score' do
      result = orchestrator.growth_status
      expect(result[:coverage]).to be_a(Float)
    end

    it 'includes model coverage details' do
      result = orchestrator.growth_status
      expect(result[:model_coverage]).to be_an(Array)
    end

    it 'reflects proposals after a growth cycle' do
      orchestrator.run_growth_cycle(max_proposals: 2)
      result = orchestrator.growth_status
      expect(result[:proposals][:total]).to be >= 2
    end
  end
end
