# frozen_string_literal: true

require 'securerandom'

require 'legion/extensions/mind_growth/version'
require 'legion/extensions/mind_growth/settings'
require 'legion/extensions/mind_growth/helpers/constants'
require 'legion/extensions/mind_growth/helpers/concept_proposal'
require 'legion/extensions/mind_growth/helpers/proposal_persistence'
require 'legion/extensions/mind_growth/helpers/proposal_store'
require 'legion/extensions/mind_growth/helpers/cognitive_models'
require 'legion/extensions/mind_growth/helpers/build_pipeline'
require 'legion/extensions/mind_growth/helpers/fitness_evaluator'
require 'legion/extensions/mind_growth/helpers/successor_worker'
require 'legion/extensions/mind_growth/helpers/phase_allocator'
require 'legion/extensions/mind_growth/runners/proposer'
require 'legion/extensions/mind_growth/runners/analyzer'
require 'legion/extensions/mind_growth/runners/builder'
require 'legion/extensions/mind_growth/runners/validator'
require 'legion/extensions/mind_growth/runners/orchestrator'
require 'legion/extensions/mind_growth/runners/wirer'
require 'legion/extensions/mind_growth/runners/integration_tester'
require 'legion/extensions/mind_growth/runners/retrospective'
require 'legion/extensions/mind_growth/runners/governance'
require 'legion/extensions/mind_growth/hooks/governance_listener'
Legion::Extensions::MindGrowth::Hooks::GovernanceListener.register
require 'legion/extensions/mind_growth/runners/risk_assessor'
require 'legion/extensions/mind_growth/helpers/composition_map'
require 'legion/extensions/mind_growth/runners/monitor'
require 'legion/extensions/mind_growth/runners/composer'
require 'legion/extensions/mind_growth/runners/dream_ideation'
require 'legion/extensions/mind_growth/runners/evolver'
require 'legion/extensions/mind_growth/runners/dashboard'
require 'legion/extensions/mind_growth/runners/swarm_builder'
require 'legion/extensions/mind_growth/runners/consensus_builder'
require 'legion/extensions/mind_growth/runners/competitive_evolver'
require 'legion/extensions/mind_growth/client'
require 'legion/extensions/mind_growth/contract'

module Legion
  module Extensions
    module MindGrowth
      extend Legion::Extensions::Core if Legion::Extensions.const_defined?(:Core, false)

      def self.transport_required? = false
      def self.skills_required? = false
      def self.remote_invocable? = false
      def self.mcp_tools? = false
      def self.mcp_tools_deferred? = false
      def self.sticky_tools? = false

      # Host01 owns the legacy binding until Host03. Reuse its class while
      # present; only selected command registration loads the owner file.
      def self.register_cli_commands(**)
        return unless defined?(Legion::CLI) && Legion::CLI.respond_to?(:register_library_commands)

        require 'legion/cli/mind_growth_command' unless Legion::CLI.const_defined?(:MindGrowth, false)
        Legion::CLI.register_library_commands(
          gem_name: 'lex-mind-growth',
          commands: [{ path: %w[ai mind_growth], command_class: Legion::CLI::MindGrowth, description: 'Autonomous cognitive architecture expansion' }]
        )
      end
      register_cli_commands
    end
  end
end
