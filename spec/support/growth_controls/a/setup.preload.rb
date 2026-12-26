# frozen_string_literal: true

# Verifier-child setup fragment only. It observes module definitions without
# requiring or looking up any target constant and never alters target code.
require 'digest/sha2'

module GaiaPhase4ChildLoadProbe
  WATCHED = %w[
    Legion::Extensions::MindGrowth::Helpers::CanaryPractice
    Legion::Extensions::MindGrowth::Helpers::RevisionFeedback
    Legion::Extensions::MindGrowth::Helpers::Canary
  ].freeze
  @events = []

  class << self
    attr_reader :events, :input_source_sha256

    def observe(event:, **)
      name = event.self.name
      return unless WATCHED.include?(name)

      @events << { owner_name: name, path: event.path, line: event.lineno, thread_id: Thread.current.object_id }
    end

    def snapshot_input(**)
      relative = 'lib/legion/extensions/mind_growth/helpers/canary_practice.rb'
      staged = File.realpath(File.join(Dir.pwd, relative))
      @input_source_sha256 = { relative => Digest::SHA256.file(staged).hexdigest.freeze }.freeze
    end

    def start(**)
      @trace ||= TracePoint.new(:class) { |event| observe(event: event) }
      @trace.enable
    end
  end
end

GaiaPhase4ChildLoadProbe.snapshot_input
GaiaPhase4ChildLoadProbe.start

# frozen_string_literal: true

# Dependency-only trusted child setup. No A/B/Canary preload or loader hook.
require 'prism'
require 'legion/json'
require 'legion/logging'
require 'legion/settings'
require 'legion/extensions/mind_growth/settings'
require 'legion/extensions/codegen/helpers/constants'
require 'legion/extensions/codegen/runners/generate'
require 'legion/extensions/codegen/runners/template'
require 'legion/extensions/codegen/runners/validate'
require 'legion/extensions/codegen/runners/from_gap'
require 'legion/extensions/codegen/runners/review_handler'
require 'legion/extensions/codegen/client'

Legion::Settings.get.load_module_settings(extensions: { mind_growth: Legion::Extensions::MindGrowth.default_settings })
raise 'Native child adoption must stay disabled' unless Legion::Settings[:extensions][:mind_growth][:local_adoption][:enabled] == false
