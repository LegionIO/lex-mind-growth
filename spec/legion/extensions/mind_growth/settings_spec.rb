# frozen_string_literal: true

require 'legion/extensions/mind_growth/settings'

RSpec.describe Legion::Extensions::MindGrowth, '.default_settings' do
  let(:proposals) { {} }
  let(:evolution) { {} }
  let(:settings) { { proposals: proposals, evolution: evolution } }
  let(:analyzer) { Legion::Extensions::MindGrowth::Runners::Analyzer }
  let(:evolver) { Legion::Extensions::MindGrowth::Runners::Evolver }
  let(:proposer) { Legion::Extensions::MindGrowth::Runners::Proposer }

  around do |example|
    Legion::Settings.with_overlay(extensions: { mind_growth: settings }) { example.run }
  end

  it 'opens operational permissions by default without inventing a request or selection' do
    defaults = described_class.default_settings

    expect(defaults).to include(autonomous_build: true)
    expect(defaults[:approved_build]).to include(enabled: true, request: nil)
    expect(defaults[:local_verification]).to include(enabled: true, request: nil)
    expect(defaults[:local_verification][:repair]).to include(enabled: true, scope: nil)
    expect(defaults[:local_adoption]).to include(enabled: true, worker_id: nil)
    expect(defaults[:local_adoption][:rollback]).to include(enabled: true, expected_generation_id: nil)
    expect(defaults[:canary_limits]).to include(max_revisions: 1, max_recovery_attempts: 1)

    builder = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.new
    expect(builder.build(configured: {}, defaults: defaults)).to equal(defaults)
  end

  it 'leaves un-enrolled settings unchanged and does not read trial controls' do
    defaults = described_class.default_settings
    builder = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.new

    expect(builder.build(configured: {}, defaults: defaults)).to equal(defaults)
    expect(builder.build(configured: { enabled: false, local_verification: { enrollment: { route: {} } } },
                         defaults:   defaults)).to equal(defaults)
    expect(builder.build(configured: { local_verification: { enabled: false, enrollment: { route: {} } } },
                         defaults:   defaults)).to equal(defaults)
  end

  it 'preserves explicit operator shutdowns over open operational defaults' do
    settings = {
      enabled: false, autonomous_build: false,
      approved_build: { enabled: false },
      local_verification: { enabled: false, repair: { enabled: false } },
      local_adoption: { enabled: false, rollback: { enabled: false } }
    }
    merged = Legion::Settings::DeepMerge.merge_defaults(defaults: described_class.default_settings, settings: settings)

    expect(merged).to include(enabled: false, autonomous_build: false)
    expect(merged[:approved_build][:enabled]).to be(false)
    expect(merged[:local_verification]).to include(enabled: false)
    expect(merged[:local_verification][:repair][:enabled]).to be(false)
    expect(merged[:local_adoption][:enabled]).to be(false)
    expect(merged[:local_adoption][:rollback][:enabled]).to be(false)
  end

  it 'rejects an enrolled trial without an explicit route' do
    configured = {
      enabled: true, base_path: '/private/growth',
      local_adoption: { worker_id: 'trial-worker' },
      local_verification: { enrollment: { trial_id: 'trial-1' } }
    }

    expect do
      Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.new.build(
        configured: configured, defaults: described_class.default_settings
      )
    end.to raise_error(ArgumentError)
  end

  it 'reads partial policy updates without mutating the caller or previous snapshots' do
    first = analyzer.settings[:proposals].freeze
    expect(first).to eq(recommendation_limit: 10, max_proposals: 3, list_limit: 20, capacity: 500, redundancy_candidate_limit: 20,
                        redundancy_threshold: 0.8, enrich: true, fallback_score: 0.7, target_distribution: {
                          cognition: 0.30, perception: 0.15, introspection: 0.12, safety: 0.12, communication: 0.10,
                          memory: 0.10, motivation: 0.06, coordination: 0.05
                        })
    expect(analyzer.settings[:proposal_persistence][:ttl_seconds]).to eq(604_800)
    proposals[:list_limit] = 2
    expect(analyzer.settings[:proposals][:list_limit]).to eq(2)
    expect(first[:list_limit]).to eq(20)
    expect(proposals).to eq(list_limit: 2)
  end

  it 'installs standalone defaults without replacing the host configuration' do
    expect(analyzer.settings).to include(described_class.default_settings)
    expect(Legion::Settings.get.merged_modules[:extensions][:mind_growth]).to eq(described_class.default_settings)
    expect(Legion::Settings::DeepMerge).not_to receive(:merge_defaults)
    Legion::Settings.with_overlay(extensions: { mind_growth: { practice: { min_failures: 1 } }, sibling: { enabled: false } }) do
      expect(analyzer.settings[:practice]).to include(min_failures: 1, history_limit: 256)
      expect(Legion::Settings[:extensions][:sibling]).to eq(enabled: false)
    end
    expect(analyzer.settings[:practice][:min_failures]).to eq(2)
  end

  it 'keeps parallel settings overlays separate between analyzer calls' do
    rows = [{ id: 'trial', task: 'review', method: 'replay', success: false, at: 10 }]
    results = [1, 2].map do |threshold|
      Thread.new do
        Legion::Settings.with_overlay(extensions: { mind_growth: { practice: { min_failures: threshold } } }) do
          analyzer.recommend_practice(task: 'review', outcomes: rows, now: 20)[:candidate]
        end
      end
    end.map(&:value)
    expect(results.first).to include(target: 'replay', evidence_ids: ['trial'])
    expect(results.last).to be_nil
    expect(analyzer.recommend_practice(task: 'review', outcomes: rows, now: 20)[:candidate]).to be_nil
  end

  it 'applies the same recommendation limit to both views of a gap analysis' do
    proposals[:recommendation_limit] = 2
    priorities = analyzer.recommend_priorities(existing_extensions: [])[:priorities]
    expect(priorities.size).to eq(2)
    expect(proposer.analyze_gaps(existing_extensions: [])[:recommendations]).to eq(priorities)
    proposals[:recommendation_limit] = 1
    expect(analyzer.recommend_priorities(existing_extensions: [])[:priorities]).to eq(priorities.first(1))
  end

  it 'respects explicit list and candidate counts even after a policy change' do
    store = Legion::Extensions::MindGrowth::Helpers::ProposalStore.new(rehydrate: false)
    allow(proposer).to receive(:proposal_store).and_return(store)
    rows = Array.new(4) { |index| { name: "lex-item-#{index}", invocation_count: index } }
    rows.each { |row| proposer.propose_concept(name: row[:name], category: :memory, enrich: false) }
    proposals[:list_limit] = 1
    expect(proposer.list_proposals[:count]).to eq(1)
    expect(store.recent.size).to eq(1)
    expect(proposer.list_proposals(status: :proposed)[:count]).to eq(1)
    expect(proposer.list_proposals(status: :proposed, limit: 2)[:count]).to eq(2)
    expect(proposer.list_proposals(limit: 3)[:count]).to eq(3)

    evolution.merge!(candidate_count: 2, summary_count: 1)
    expect(evolver.select_for_improvement(extensions: rows)[:count]).to eq(2)
    expect(evolver.select_for_improvement(extensions: rows, count: 3)[:count]).to eq(3)
    expect(evolver.evolution_summary(extensions: rows)[:improvement_candidates].size).to eq(1)
    expect(evolver.evolution_summary(extensions: rows, count: 4)[:improvement_candidates].size).to eq(4)
  end

  it 'keeps weak-link, fitness and retrospective classifications aligned at the default pruning boundary' do
    evaluator = Legion::Extensions::MindGrowth::Helpers::FitnessEvaluator
    retrospective = Legion::Extensions::MindGrowth::Runners::Retrospective
    rows = [{ name: 'example', impact_score: 0.5, health_score: 1.0, invocation_count: 0 }]
    expect(evaluator.fitness(extension: rows.first)).to eq(0.4)
    expect(analyzer.identify_weak_links(extensions: rows)[:count]).to eq(0)
    evolution[:improvement_threshold] = 0.5
    expect(analyzer.identify_weak_links(extensions: rows)[:count]).to eq(1)
    expect(evaluator.improvement_candidates(extensions: rows)).to eq(rows)
    expect(retrospective.trend_analysis(extensions: rows)[:snapshot]).to include(healthy_extensions: 0, improvement_candidates: 1, prune_candidates: 0)
  end

  it 'applies live drift and weakness thresholds with the original comparison semantics' do
    item = { name: 'example', invocation_count: 6, impact_score: 0.4, error_rate: 0.1, avg_latency_ms: 800, drift_score: 0.4 }
    expect(evolver.propose_improvement(extension: item)[:weaknesses]).to be_empty
    evolution.merge!(speciation_drift_threshold: 0.4, min_invocations: 7, high_error_rate: 0.05, high_latency_ms: 700, low_impact: 0.5)
    expect(evolver.propose_improvement(extension: item)[:weaknesses]).to contain_exactly(:low_invocations, :high_error_rate, :high_latency, :low_impact)
    expect(evolver.evolution_summary(extensions: [item])[:speciation_candidates]).to eq(['example'])
    expect(Legion::Extensions::MindGrowth::Runners::Monitor.decay_check(extensions: [item])[:decayed]).to eq([item])
  end

  it 'rejects invalid counts, malformed sections, nonfinite scores and overlapping prune classifications' do
    [{ capacity: 0 }, { list_limit: 1.1 }, { max_proposals: '3' }, { recommendation_limit: 0 }, { redundancy_candidate_limit: -1 },
     { redundancy_threshold: 1.01 }, { redundancy_threshold: Float::NAN }].each do |invalid|
      proposals.replace(invalid)
      expect { proposer.analyze_gaps(existing_extensions: []) }.to raise_error(ArgumentError, /proposals\./)
    end
    [{ summary_count: nil }, { unranked_percentile: 101 }, { min_invocations: 1.5 }, { improvement_threshold: 0.2 }, { high_latency_ms: 0 },
     { high_error_rate: Float::INFINITY }, { low_impact: -0.1 }, { speciation_drift_threshold: false }].each do |invalid|
      evolution.replace(invalid)
      expect { analyzer.identify_weak_links(extensions: []) }.to raise_error(ArgumentError, /evolution\./)
    end
    settings[:proposal_persistence] = nil
    persistence = Legion::Extensions::MindGrowth::Helpers::ProposalPersistence.new
    allow(persistence).to receive(:cache_connected?).and_return(true)
    expect { persistence.save_votes({}) }.to raise_error(ArgumentError, /proposal_persistence/)
  end

  describe 'fitness and monitoring' do
    let(:evaluator) { Legion::Extensions::MindGrowth::Helpers::FitnessEvaluator }
    let(:monitor) { Legion::Extensions::MindGrowth::Runners::Monitor }
    let(:validator) { Legion::Extensions::MindGrowth::Runners::Validator }
    let(:retrospective) { Legion::Extensions::MindGrowth::Runners::Retrospective }

    it 'uses a single ordered pair of thresholds for all diagnostic views' do
      evolution.merge!(prune_threshold: 0.3, improvement_threshold: 0.5,
                       fitness_weights: { invocation_rate: 0, impact_score: 1, health: 0 })
      rows = [0.29, 0.3, 0.5].map { |impact| { name: "item-#{impact}", impact_score: impact, invocation_count: 100 } }
      expect(evaluator.prune_candidates(extensions: rows)).to eq([rows.first])
      expect(evaluator.improvement_candidates(extensions: rows)).to eq([rows[1]])
      expect(validator.validate_fitness(extensions: rows)).to include(prune_candidates: 1, improvement_candidates: 1)
      expect(retrospective.trend_analysis(extensions: rows)[:snapshot]).to include(healthy_extensions: 1, prune_candidates: 1, improvement_candidates: 1)
      expect(monitor.health_summary(extensions: rows)[:prune_candidates]).to eq([rows.first])
      expect(monitor.decay_check(extensions: rows)[:decayed]).to eq([rows.first])
      expect(monitor.auto_prune(extensions: rows)[:pruned]).to eq([rows.first])
      expect(evolver.evolution_summary(extensions: rows)[:prune_candidates]).to eq(['item-0.29'])
      evolution[:prune_threshold] = 0
      expect(evaluator.prune_candidates(extensions: rows)).to be_empty
      expect(evaluator.improvement_candidates(extensions: rows)).to eq(rows.first(2))
      expect(monitor.decay_check(extensions: rows)[:decayed]).to be_empty
    end

    it 'uses a validated weight snapshot, scale and missing values without changing input' do
      evolution.merge!(invocation_scale: 100, latency_scale_ms: 1000, default_impact_score: 0.25, default_health_score: 0.8,
                       fitness_weights: { invocation_rate: 0.4, impact_score: 0.2, health: 0.5, error_penalty: -0.2, latency_penalty: -0.1 })
      snapshot = evaluator.settings[:evolution]
      snapshot[:fitness_weights].freeze
      snapshot[:health_levels].freeze
      snapshot.freeze
      expect(evaluator.fitness(extension: { invocation_count: 9, avg_latency_ms: 500, error_rate: 0.5 }, evolution: snapshot)).to eq(0.5)
      item = { invocation_count: 9, avg_latency_ms: 500, error_rate: 0.5 }
      expect(evaluator.fitness(extension: item)).to eq(0.5)
      expect(monitor.impact_score(extension: item)[:impact]).to eq(0.25)
      evolution[:fitness_weights][:impact_score] = 0.6
      expect(evaluator.fitness(extension: item)).to eq(0.6)
      expect(snapshot[:fitness_weights][:impact_score]).to eq(0.2)
      expect(item).not_to have_key(:impact_score)
    end

    it 'classifies levels in score order even when configuration keys arrive out of order' do
      evolution[:health_levels] = { degraded: 0.1, fair: 0.45, excellent: 0.75, good: 0.55 }
      expect(monitor.health_check(extension: {})).to include(fitness: 0.4, health_level: :degraded, alert: true)
      evolution[:health_levels][:fair] = 0.4
      expect(monitor.health_check(extension: {})).to include(health_level: :fair, alert: false)
      expect(monitor.health_summary(extensions: [{}])[:by_health_level]).to include(fair: 1, degraded: 0)
    end

    it 'reads a single snapshot per multi-item report' do
      rows = Array.new(3) { { invocation_count: 9 } }
      expect(monitor).to receive(:settings).once.and_call_original
      expect(validator).to receive(:settings).once.and_call_original
      expect(evolver).to receive(:settings).once.and_call_original
      expect(retrospective).to receive(:settings).once.and_call_original
      expect(evaluator).not_to receive(:settings)
      monitor.health_summary(extensions: rows)
      validator.validate_fitness(extensions: rows)
      evolver.evolution_summary(extensions: rows)
      retrospective.trend_analysis(extensions: rows)
    end

    it 'rejects invalid values before ranking' do
      [{ prune_threshold: 0.4 }, { prune_threshold: 0.7, improvement_threshold: 0.5 }, { prune_threshold: -0.1 },
       { fitness_weights: { health: -1 } }, { fitness_weights: { error_penalty: 0.5 } },
       { fitness_weights: { invocation_rate: 0, health: 0, impact_score: 0 } }, { fitness_weights: { latency_penalty: Float::NAN } },
       { fitness_weights: nil }, { health_levels: { good: 0.4 } }, { health_levels: { excellent: 0.5 } },
       { health_levels: { fair: '0.4' } }, { invocation_scale: 1 }, { latency_scale_ms: 0 },
       { default_health_score: Float::INFINITY }, { default_impact_score: false }].each do |invalid|
        evolution.replace(invalid)
        expect { evaluator.rank(extensions: []) }.to raise_error(ArgumentError, /evolution\./)
      end
    end

    it 'uses the retrospective sample count and rate cutoffs only for recommendations' do
      settings[:retrospective] = { session_limit: 1, analysis_limit: 2, min_samples: 2, low_success_rate: 0.6,
                                  high_success_rate: 0.8, recurring_failures: 1 }
      rows = [{ name: 'one', status: :build_failed, category: :memory }, { name: 'two', status: :passing, category: :memory }]
      allow(proposer).to receive(:list_proposals).with(limit: 2).and_return({ proposals: rows })
      allow(proposer).to receive(:list_proposals).with(limit: 1).and_return({ proposals: rows.first(1) })
      expect(retrospective.session_report[:summary][:recent_failed].size).to eq(1)
      recommendations = retrospective.learning_extraction.dig(:learnings, :recommendations)
      expect(recommendations.map { |rec| rec[:type] }).to contain_exactly(:avoid_category, :investigate_failures)
      settings[:retrospective][:low_success_rate] = 0.8
      expect { retrospective.learning_extraction }.to raise_error(ArgumentError, /retrospective\.low_success_rate/)
    end
  end
end
