# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/build_workspace'
require 'legion/extensions/mind_growth/helpers/canary'

module Legion
  module Extensions
    module MindGrowth
      class Client
        def initialize(fixture_measurements: nil, public_interface: nil, **)
          @fixture_measurements = fixture_measurements
          @public_interface = public_interface
        end

        # Proposer delegation
        def analyze_gaps(**)       = Legion::Extensions::MindGrowth::Runners::Proposer.analyze_gaps(**)
        def propose_concept(**)    = Legion::Extensions::MindGrowth::Runners::Proposer.propose_concept(**)
        def evaluate_proposal(**)  = Legion::Extensions::MindGrowth::Runners::Proposer.evaluate_proposal(**)
        def list_proposals(**)     = Legion::Extensions::MindGrowth::Runners::Proposer.list_proposals(**)
        def proposal_stats(**)     = Legion::Extensions::MindGrowth::Runners::Proposer.proposal_stats(**)

        # Analyzer delegation
        def cognitive_profile(**)    = Legion::Extensions::MindGrowth::Runners::Analyzer.cognitive_profile(**)
        def identify_weak_links(**)  = Legion::Extensions::MindGrowth::Runners::Analyzer.identify_weak_links(**)
        def recommend_priorities(**) = Legion::Extensions::MindGrowth::Runners::Analyzer.recommend_priorities(**)
        def recommend_practice(**)   = Legion::Extensions::MindGrowth::Runners::Analyzer.recommend_practice(**)
        def recommend_revision(**)   = Legion::Extensions::MindGrowth::Runners::Analyzer.recommend_revision(**)
        def calibrate_forecast(**)   = Legion::Extensions::MindGrowth::Runners::Analyzer.calibrate_forecast(**)

        # Builder delegation
        def build_extension(**) = Legion::Extensions::MindGrowth::Runners::Builder.build_extension(**)
        def build_status(**)    = Legion::Extensions::MindGrowth::Runners::Builder.build_status(**)

        # A local owner can request the existing pipeline with mandatory
        # review and verification. Caller fields cannot expand the workspace.
        def build_approved_extension(proposal_id:, implementation: nil, **)
          Legion::Extensions::MindGrowth::Runners::Builder.build_extension(
            proposal_id: proposal_id, require_verifier: true, implementation: implementation
          )
        end

        # Validator delegation
        # Project verification is an explicit local client operation. The
        # corresponding runner continues to validate only proposal metadata.
        def validate_proposal(proposal_id:, verify_project: false, **)
          result = Legion::Extensions::MindGrowth::Runners::Validator.validate_proposal(proposal_id: proposal_id, **)
          return result unless result[:valid] && verify_project == true

          proposal = Legion::Extensions::MindGrowth::Runners::Proposer.get_proposal_object(proposal_id)
          workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new
          permission = workspace.prepare(proposal: proposal)
          project = permission[:success] ? workspace.verify : permission
          issues = project[:success] ? [] : [project[:error].to_s]
          result.merge(success: project[:success], valid: project[:success], issues: issues, project: project)
        end

        def validate_scores(**)   = Legion::Extensions::MindGrowth::Runners::Validator.validate_scores(**)
        def validate_fitness(**)  = Legion::Extensions::MindGrowth::Runners::Validator.validate_fitness(**)

        # Orchestrator delegation
        def run_growth_cycle(**) = Legion::Extensions::MindGrowth::Runners::Orchestrator.run_growth_cycle(**)
        def growth_status(**)    = Legion::Extensions::MindGrowth::Runners::Orchestrator.growth_status(**)

        def compare_candidate(reference:, **)
          comparison = Legion::Extensions::MindGrowth::Helpers::Canary.new(fixture_measurements: @fixture_measurements,
                                                                           public_interface:     @public_interface)
          comparison.compare(reference: reference)
        end

        # Retrospective delegation
        def session_report(**)      = Legion::Extensions::MindGrowth::Runners::Retrospective.session_report(**)
        def trend_analysis(**)      = Legion::Extensions::MindGrowth::Runners::Retrospective.trend_analysis(**)
        def learning_extraction(**) = Legion::Extensions::MindGrowth::Runners::Retrospective.learning_extraction(**)

        # Governance delegation
        def submit_proposal(**)    = Legion::Extensions::MindGrowth::Runners::Governance.submit_proposal(**)
        def vote_on_proposal(**)   = Legion::Extensions::MindGrowth::Runners::Governance.vote_on_proposal(**)
        def tally_votes(**)        = Legion::Extensions::MindGrowth::Runners::Governance.tally_votes(**)
        def approve_proposal(**)   = Legion::Extensions::MindGrowth::Runners::Governance.approve_proposal(**)
        def reject_proposal(**)    = Legion::Extensions::MindGrowth::Runners::Governance.reject_proposal(**)
        def governance_stats(**)   = Legion::Extensions::MindGrowth::Runners::Governance.governance_stats(**)

        # RiskAssessor delegation
        def assess_risk(**)   = Legion::Extensions::MindGrowth::Runners::RiskAssessor.assess_risk(**)
        def risk_summary(**)  = Legion::Extensions::MindGrowth::Runners::RiskAssessor.risk_summary(**)

        # Monitor delegation
        def review_outcomes(**) = Legion::Extensions::MindGrowth::Runners::Monitor.review_outcomes(**)
        def review_workflow(**) = Legion::Extensions::MindGrowth::Runners::Monitor.review_workflow(**)

        # Only a local operator sees an unresolved canary. The shared runner
        # serves technical inputs for dreams, never the operator's comparison.
        def review_changes(**)
          result = Legion::Extensions::MindGrowth::Runners::Monitor.review_changes(**)
          canary = Legion::Extensions::MindGrowth::Helpers::Canary.new
          return result unless canary.settings[:canary] && canary.settings[:canary_limits][:max_revisions] == 1

          question = canary.run(generate: false)[:technical_question]
          question ? result.merge(canary_question: question) : result
        end

        def health_check(**)    = Legion::Extensions::MindGrowth::Runners::Monitor.health_check(**)
        def usage_stats(**)     = Legion::Extensions::MindGrowth::Runners::Monitor.usage_stats(**)
        def impact_score(**)    = Legion::Extensions::MindGrowth::Runners::Monitor.impact_score(**)
        def decay_check(**)     = Legion::Extensions::MindGrowth::Runners::Monitor.decay_check(**)
        def auto_prune(**)      = Legion::Extensions::MindGrowth::Runners::Monitor.auto_prune(**)
        def health_summary(**)  = Legion::Extensions::MindGrowth::Runners::Monitor.health_summary(**)

        # Composer delegation
        def add_composition(**)      = Legion::Extensions::MindGrowth::Runners::Composer.add_composition(**)
        def remove_composition(**)   = Legion::Extensions::MindGrowth::Runners::Composer.remove_composition(**)
        def evaluate_output(**)      = Legion::Extensions::MindGrowth::Runners::Composer.evaluate_output(**)
        def composition_stats(**)    = Legion::Extensions::MindGrowth::Runners::Composer.composition_stats(**)
        def suggest_compositions(**) = Legion::Extensions::MindGrowth::Runners::Composer.suggest_compositions(**)
        def list_compositions(**)    = Legion::Extensions::MindGrowth::Runners::Composer.list_compositions(**)

        # DreamIdeation delegation
        def generate_dream_proposals(**) = Legion::Extensions::MindGrowth::Runners::DreamIdeation.generate_dream_proposals(**)
        def dream_agenda_items(**)       = Legion::Extensions::MindGrowth::Runners::DreamIdeation.dream_agenda_items(**)
        def enrich_from_dream_context(**) = Legion::Extensions::MindGrowth::Runners::DreamIdeation.enrich_from_dream_context(**)

        # Evolver delegation
        def select_for_improvement(**) = Legion::Extensions::MindGrowth::Runners::Evolver.select_for_improvement(**)
        def propose_improvement(**)    = Legion::Extensions::MindGrowth::Runners::Evolver.propose_improvement(**)
        def replace_extension(**)      = Legion::Extensions::MindGrowth::Runners::Evolver.replace_extension(**)
        def merge_extensions(**)       = Legion::Extensions::MindGrowth::Runners::Evolver.merge_extensions(**)
        def evolution_summary(**)      = Legion::Extensions::MindGrowth::Runners::Evolver.evolution_summary(**)

        # SwarmBuilder delegation
        def create_build_swarm(**)    = Legion::Extensions::MindGrowth::Runners::SwarmBuilder.create_build_swarm(**)
        def join_build_swarm(**)      = Legion::Extensions::MindGrowth::Runners::SwarmBuilder.join_build_swarm(**)
        def execute_swarm_build(**)   = Legion::Extensions::MindGrowth::Runners::SwarmBuilder.execute_swarm_build(**)
        def complete_build_swarm(**) = Legion::Extensions::MindGrowth::Runners::SwarmBuilder.complete_build_swarm(**)
        def swarm_build_status(**)    = Legion::Extensions::MindGrowth::Runners::SwarmBuilder.swarm_build_status(**)
        def active_build_swarms(**)   = Legion::Extensions::MindGrowth::Runners::SwarmBuilder.active_build_swarms(**)

        # ConsensusBuilder delegation
        def propose_to_swarm(**)    = Legion::Extensions::MindGrowth::Runners::ConsensusBuilder.propose_to_swarm(**)
        def vote_in_swarm(**)       = Legion::Extensions::MindGrowth::Runners::ConsensusBuilder.vote_in_swarm(**)
        def tally_swarm_votes(**)   = Legion::Extensions::MindGrowth::Runners::ConsensusBuilder.tally_swarm_votes(**)
        def resolve_disagreement(**) = Legion::Extensions::MindGrowth::Runners::ConsensusBuilder.resolve_disagreement(**)
        def consensus_summary(**) = Legion::Extensions::MindGrowth::Runners::ConsensusBuilder.consensus_summary(**)

        # CompetitiveEvolver delegation
        def create_competition(**)    = Legion::Extensions::MindGrowth::Runners::CompetitiveEvolver.create_competition(**)
        def run_trial(**)             = Legion::Extensions::MindGrowth::Runners::CompetitiveEvolver.run_trial(**)
        def compare_results(**)       = Legion::Extensions::MindGrowth::Runners::CompetitiveEvolver.compare_results(**)
        def declare_winner(**)        = Legion::Extensions::MindGrowth::Runners::CompetitiveEvolver.declare_winner(**)
        def competition_status(**)    = Legion::Extensions::MindGrowth::Runners::CompetitiveEvolver.competition_status(**)
        def active_competitions(**)   = Legion::Extensions::MindGrowth::Runners::CompetitiveEvolver.active_competitions(**)
        def competition_history(**)   = Legion::Extensions::MindGrowth::Runners::CompetitiveEvolver.competition_history(**)

        # Dashboard delegation
        def extension_timeline(**) = Legion::Extensions::MindGrowth::Runners::Dashboard.extension_timeline(**)
        def category_distribution(**) = Legion::Extensions::MindGrowth::Runners::Dashboard.category_distribution(**)
        def build_metrics(**)          = Legion::Extensions::MindGrowth::Runners::Dashboard.build_metrics(**)
        def top_extensions(**)         = Legion::Extensions::MindGrowth::Runners::Dashboard.top_extensions(**)
        def bottom_extensions(**)      = Legion::Extensions::MindGrowth::Runners::Dashboard.bottom_extensions(**)
        def recent_proposals(**)       = Legion::Extensions::MindGrowth::Runners::Dashboard.recent_proposals(**)
        def full_dashboard(**)         = Legion::Extensions::MindGrowth::Runners::Dashboard.full_dashboard(**)
      end
    end
  end
end
