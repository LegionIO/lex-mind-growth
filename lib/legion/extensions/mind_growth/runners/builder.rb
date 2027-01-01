# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/model_response'
require 'legion/extensions/mind_growth/helpers/build_pipeline'
require 'legion/extensions/mind_growth/helpers/build_workspace'
require 'legion/extensions/mind_growth/helpers/verified_build'
require 'legion/extensions/mind_growth/runners/proposer'
require 'legion/extensions/mind_growth/helpers/build_stages'

module Legion
  module Extensions
    module MindGrowth
      module Runners
        module Builder
          include Legion::Extensions::MindGrowth::Helpers::BuildStages
          include Legion::Settings::Helper

          # rubocop:disable-next Style/ModuleFunction -- Runner discovery requires public instance methods.
          extend self

          def build_extension(proposal_id:, base_path: nil, require_verifier: false, implementation: nil, **)
            return { success: false, error: :verified_build_required } if implementation && !require_verifier

            proposal = find_proposal(proposal_id)
            unless proposal
              log.warn "operation=build_extension proposal_id=#{proposal_id} reason=not_found"
              return { success: false, error: :not_found }
            end

            pipeline = Legion::Extensions::MindGrowth::Helpers::BuildPipeline.new(proposal: proposal)
            return rejected_build(proposal: proposal, pipeline: pipeline) if proposal.status == :rejected

            helper = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace
            workspace = helper.new if require_verifier || helper.verifier_available?
            target = build_target(proposal: proposal, workspace: workspace, base_path: base_path, require_review: require_verifier)
            unless target[:success]
              pipeline.advance!(target.merge(step: :preflight, retryable: false))
              log.warn "operation=build_extension proposal_id=#{proposal_id} status=held reason=#{target[:error]}"
              return target.merge(pipeline: pipeline.to_h, proposal: proposal.to_h)
            end
            log.debug { "operation=build_extension proposal_id=#{proposal_id} extension=#{proposal.name} stage=#{pipeline.stage}" }
            proposal.transition!(:building)
            persist_proposal(proposal)
            verified = if require_verifier
                         Legion::Extensions::MindGrowth::Helpers::VerifiedBuild.new(
                           proposal: proposal, path: ext_path(proposal, target.fetch(:path)), implementation: implementation
                         )
                       end
            run_stages(pipeline: pipeline, workspace: workspace, proposal: proposal, base_path: target.fetch(:path), verified: verified)

            return rejected_build(proposal: proposal, pipeline: pipeline) if proposal.status == :rejected

            finish_build(proposal: proposal, pipeline: pipeline)
          end

          def build_status(proposal_id:, **)
            proposal = find_proposal(proposal_id)
            log.debug { "operation=build_status proposal_id=#{proposal_id} status=#{proposal&.status || :not_found}" }
            return { success: false, error: :not_found } unless proposal

            { success: true, name: proposal.name, status: proposal.status }
          end
        end
      end
    end
  end
end
