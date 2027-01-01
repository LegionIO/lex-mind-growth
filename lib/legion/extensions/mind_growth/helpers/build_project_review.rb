# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/build_workspace'
require 'legion/logging'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # The existing build authorization is checked before this call. These roots
        # constrain the workload location; they do not grant permission.
        class BuildProjectReview
          include Legion::Logging::Helper

          def initialize(proposal:, path:)
            @proposal = proposal
            @path = path
          end

          def call(sources:)
            root = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve(base_path: File.dirname(@path))
            expected = root[:success] && File.join(root[:path], "lex-#{@proposal.name.delete_prefix('lex-')}")
            return unavailable(:invalid_project) unless expected == @path && File.realpath(@path) == @path
            return unavailable(:eval_unavailable) unless defined?(Legion::Extensions::Eval::Client)

            client = Legion::Extensions::Eval::Client.new(project_roots: [@path])
            return unavailable(:project_review_unavailable) unless client.respond_to?(:review_project)

            client.review_project(path: @path, sources: sources,
                                  context: { source: 'mind_growth', proposal_id: @proposal.id, project_path: @path })
          rescue ArgumentError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :review_build_project)
            unavailable(:project_review_error).merge(error: e.message)
          end

          private

          def unavailable(reason) = { success: false, verdict: 'reject', reason: reason }
        end
      end
    end
  end
end
