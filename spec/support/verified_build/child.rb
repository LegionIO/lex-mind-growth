# frozen_string_literal: true

require 'rspec/core'
require 'spec_helper'
require 'rspec/mocks/standalone'
require 'fileutils'
require 'digest'
require 'legion/extensions/codegen/runners/generate'
require 'legion/extensions/codegen/runners/from_gap'
require 'legion/extensions/codegen/runners/validate'
require 'legion/extensions/eval'
require 'legion/extensions/exec'

require 'legion/extensions/agentic/self/settings'
require 'legion/extensions/agentic/self/metacognition/runners/registry'

module VerifiedBuildSupport
  # Transport doubles exist in this test child only. Native gates remain real.
  class Child
    include RSpec::Mocks::ExampleMethods

    def initialize(directory:, scenario:)
      @directory = File.realpath(directory)
      @scenario = scenario
      @workspace = File.join(@directory, 'workspace')
      FileUtils.mkdir_p(@workspace)
      @report = { evidence_kind: 'RSpec_test_transport_only_not_native_daemon_or_RSI',
                  registry_calls: 0, review_calls: 0, transport_calls: 0, generation_calls: 0, events: [], candidate_files: {} }
    end

    def run
      growth = { enabled: true, autonomous_build: true, base_path: @workspace, canary: nil,
                 local_verification: { enabled: false }, local_adoption: { enabled: false }, build: { max_fix_attempts: 1 } }
      validation = { syntax_check: true, run_specs: true, llm_review: true, quality_gate: { enabled: false } }
      Legion::Settings.with_overlay(extensions: { mind_growth: growth, exec: { enabled: true, remote_invocable: true, mcp_tools: true } },
                                    codegen:    { self_generate: { validation: validation, runner_method: { output_dir: @workspace } } }) do
        prepare
        instrument
        grant = @scenario == 'ungranted_existing' || generated? ? nil : selection
        @report[:before_files] = @path ? inventory : {}
        @report[:result] = @client.build_approved_extension(proposal_id: @proposal_id, implementation: grant)
        @report[:after_files] = inventory
        @report[:usable] = invoke_product if @report[:result][:success]
        @report
      end
    end

    private

    def prepare
      @client = Legion::Extensions::MindGrowth::Client.new
      declaration = { name: 'lex-verified-build-product', category: :cognition, description: 'An inert local echo implementation.',
                      helpers: [{ name: 'state', methods: [{ name: 'read', params: ['value'] }] }],
                      runner_methods: [{ name: 'call', params: ['value'] }], enrich: false }
      proposal = @client.propose_concept(**declaration)
      raise 'ordinary proposal was not created' unless proposal[:success]

      @proposal_id = proposal[:proposal][:id]
      @report[:owner_approval] = @client.approve_proposal(proposal_id: @proposal_id)
      return if generated?

      @report[:scaffold] = Legion::Extensions::Codegen::Runners::Generate.scaffold_extension(
        name: 'verified-build-product', module_name: 'VerifiedBuildProduct', description: declaration[:description],
        helpers: declaration[:helpers], runner_methods: declaration[:runner_methods], base_path: @workspace
      )
      raise 'actual Codegen scaffold failed' unless @report[:scaffold][:success]

      @path = @report[:scaffold][:path]
      @report[:scaffold_files] = inventory
      supply_implementation
    end

    def supply_implementation
      targets.each do |file|
        source = File.binread(file)
        source = source.gsub(/raise NotImplementedError, 'Implement \w+ before registration'/,
                             file.include?('/runners/') ? '{ success: true, value: value }' : 'value')
        File.binwrite(file, source)
      end
      File.write(File.join(@path, 'spec', 'product_behavior_spec.rb'), <<~SOURCE)
        # frozen_string_literal: true

        RSpec.describe Legion::Extensions::VerifiedBuildProduct::Client do
          it 'returns the supplied value through the usable product' do
            expect(described_class.new.call(value: 'ready')).to eq(success: true, value: 'ready')
          end
        end
      SOURCE
      return unless @scenario == 'failing_product'

      runner = targets.find { |file| file.include?('/runners/') }
      File.write(runner, File.read(runner).sub('value: value', "value: 'incorrect'"))
    end

    def targets
      Dir.glob(File.join(@path, 'lib/**/{helpers,runners}/*.rb'))
    end

    def inventory
      Legion::Extensions::MindGrowth::Helpers::VerifiedBuild.inventory(path: @path)
    end

    def selection
      files = inventory
      { mode: 'operator_supplied', proposal_id: @proposal_id, files_sha256: files,
        project_sha256: Legion::Extensions::MindGrowth::Helpers::VerifiedBuild.project_digest(files: files) }
    end

    def instrument
      instrument_transport
      instrument_scaffold
      instrument_registry
      instrument_preparation
      instrument_review
    end

    def instrument_transport
      allow(Legion::LLM).to receive(:started?).and_return(true)
      allow(Legion::LLM).to receive(:chat) do |**arguments|
        if arguments.dig(:caller, :operation).to_s == 'implement_stub'
          generated_reply(arguments: arguments)
        else
          review_response
        end
      end
      allow(Legion::Extensions::Codegen::Runners::FromGap).to receive(:llm_chat) do |*positional, **arguments|
        message = arguments[:message] || positional.first
        generated_reply(arguments: arguments.merge(message: message))
      end
      allow(Legion::Extensions::Codegen::Runners::FromGap).to receive(:llm_available?).and_return(true)
    end

    def review_response
      @report[:transport_calls] += 1
      body = { recommendation: 'approve', confidence: 1.0, issues: [],
               explanation: 'Deterministic test transport, not an independent model judgment.' }
      Legion::LLM::Inference::Response.build(
        request_id: "verified-build-review-#{@report[:transport_calls]}",
        conversation_id: "verified-build-conversation-#{@report[:transport_calls]}",
        message: { content: Legion::JSON.dump(body) },
        routing: { provider: 'test', instance: 'verified-build', model: 'test-review' },
        tokens: { output: 32 }, stop: { reason: 'end_turn' }
      )
    end

    def instrument_scaffold
      return unless generated?

      allow(Legion::Extensions::Codegen::Runners::Generate).to receive(:scaffold_extension).and_wrap_original do |original, **arguments|
        result = original.call(**arguments)
        @path = result.fetch(:path)
        @report[:scaffold] = result
        @report[:scaffold_files] = inventory
        @report[:before_files] = inventory
        @report[:events] << 'scaffold'
        result
      end
    end

    def instrument_registry
      registry = Legion::Extensions::Agentic::Self::Metacognition::Runners::Registry
      allow(registry).to receive(:register_extension).and_wrap_original do |original, **arguments|
        @report[:registry_calls] += 1
        @report[:events] << 'register'
        original.call(**arguments)
      end
    end

    def instrument_preparation
      allow(Legion::Extensions::Exec::Runners::Bundler).to receive(:prepare_project).and_wrap_original do |original, **arguments|
        result = original.call(**arguments)
        @report[:preparation] = result
        @report[:events] << 'prepare'
        mutate_preparation if @scenario.start_with?('prepare_')
        result
      end
    end

    def instrument_review
      allow(Legion::Extensions::Eval::Client).to receive(:new).and_wrap_original do |constructor, **options|
        client = constructor.call(**options)
        allow(client).to receive(:review_project).and_wrap_original do |original, **arguments|
          @report[:review_calls] += 1
          @report[:events] << 'review'
          @report[:at_review_files] = inventory
          result = original.call(**arguments).dup
          @report[:review_envelope] =
            result.slice(:success, :verdict, :reason, :error, :files_sha256, :project_sha256, :spec_sha256, :input_pins, :verification)
          mutate_review(result: result)
          result
        end
        client
      end
    end

    def generated? = @scenario.start_with?('generated_')

    def generated_reply(arguments:)
      raise 'unexpected test generation transport' unless generated? && arguments.dig(:caller, :operation).to_s == 'implement_stub'

      @report[:generation_calls] += 1
      @report[:events] << 'generate'
      message = arguments.fetch(:message)
      file = targets.find { |name| message.include?(File.binread(name)) }
      raise 'test transport could not bind the original stub' unless file

      code = File.binread(file).gsub(/raise NotImplementedError, 'Implement \w+ before registration'/,
                                     file.include?('/runners/') ? '{ success: true, value: value }' : 'value')
      code = 'def incomplete(' if @scenario == 'generated_rejected_second' && @report[:generation_calls] == 2
      @report[:candidate_files][file.delete_prefix("#{@path}/")] = Digest::SHA256.hexdigest(code)
      { content: code }
    end

    def mutate_preparation
      case @scenario
      when 'prepare_gemfile' then mutate(relative: 'Gemfile')
      when 'prepare_spec' then mutate(relative: 'spec/product_behavior_spec.rb')
      when 'prepare_extra_file' then mutate(relative: 'lib/operator_added.rb')
      end
    end

    def mutate_review(result:)
      case @scenario
      when 'stale_source' then mutate(relative: targets.first.delete_prefix("#{@path}/"))
      when 'stale_spec' then mutate(relative: 'spec/product_behavior_spec.rb')
      when 'stale_project' then mutate(relative: 'Gemfile')
      when 'unexpected_file' then mutate(relative: 'lib/operator_added.rb')
      when 'extra_review_source'
        result[:files_sha256] = result[:files_sha256].dup
        result[:files_sha256]['lib/unreviewed.rb'] = '0' * 64
      when 'alias_review_source'
        result[:files_sha256] = result[:files_sha256].dup
        key = result[:files_sha256].keys.first
        result[:files_sha256][key.to_s.delete_prefix("#{@path}/")] = result[:files_sha256].fetch(key)
      when 'alias_review_pins'
        result[:input_pins] = result[:input_pins].dup
        key = result[:input_pins].keys.first
        alternate = key.is_a?(Symbol) ? key.to_s : key.to_sym
        result[:input_pins][alternate] = result[:input_pins].fetch(key)
      when 'wrong_review_project' then result[:project_sha256] = '0' * 64
      when 'wrong_review_specs' then result[:spec_sha256] = '0' * 64
      end
    end

    def mutate(relative:)
      file = File.join(@path, relative)
      File.open(file, 'a') { |output| output.write("\n# independent operator intervention\n") }
      @report[:mutated_path] = relative
      @report[:mutation_sha256] = Digest::SHA256.file(file).hexdigest
    end

    def invoke_product
      $LOAD_PATH.unshift(File.join(@path, 'lib'))
      require 'legion/extensions/verified_build_product'
      client = Legion::Extensions::VerifiedBuildProduct::Client.new
      method = client.method(:call)
      file = File.realpath(method.source_location.first)
      @report[:usable_source] = { path: file, sha256: Digest::SHA256.file(file).hexdigest, owner: method.owner.name }
      client.call(value: 'ready')
    end
  end
end

report = VerifiedBuildSupport::Child.new(directory: ARGV.fetch(0), scenario: ARGV.fetch(1)).run
File.write(ARGV.fetch(2), Legion::JSON.dump(report))
