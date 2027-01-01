# frozen_string_literal: true

require 'tmpdir'
require 'fileutils'
require 'securerandom'

RSpec.describe Legion::Extensions::MindGrowth::Runners::Builder do
  subject(:builder) { described_class }

  around do |example|
    Dir.mktmpdir('mind-growth-builder', Etc.systmpdir) do |base_path|
      @isolated_build_root = base_path
      example.run
    end
  ensure
    @isolated_build_root = nil
  end

  # Reset proposer store before each example
  before do
    Legion::Extensions::MindGrowth::Runners::Proposer.instance_variable_get(:@proposal_store).set(nil)
    allow(builder).to receive(:build_extension).and_wrap_original do |method, **options|
      method.call(**options, base_path: options[:base_path] || @isolated_build_root)
    end
  end

  let(:proposal_id) do
    result = Legion::Extensions::MindGrowth::Runners::Proposer.propose_concept(
      name: 'lex-buildable', category: :cognition, description: 'a buildable proposal', enrich: false
    )
    result[:proposal][:id]
  end

  shared_context 'with completed implementation stages' do
    before do
      allow(builder).to receive_messages(scaffold_stage:  { success: true, stage: :scaffold, files: 3 },
                                         implement_stage: { success: true, stage: :implement, files_implemented: 1,
total_files: 1 })
    end
  end

  shared_context 'with completed checks' do
    before do
      stub_const('Legion::Extensions::Exec::Runners::Bundler', Module.new)
      allow(Legion::Extensions::Exec::Runners::Bundler).to receive_messages(
        install:      { success: true },
        exec_rspec:   { success: true, parsed: { examples: 4, failures: 0, pending: 1, passed: true } },
        exec_rubocop: { success: true, parsed: { files: 0, offenses: 0, clean: true }, stdout: '3 files inspected, no offenses detected' }
      )
    end
  end

  describe '.build_extension' do
    [true, false].each do |available|
      it "keeps a rejected proposal out of scaffolding with local verification available=#{available}" do
        client = Legion::Extensions::MindGrowth::Client.new
        client.reject_proposal(proposal_id: proposal_id)
        allow(Legion::Extensions::MindGrowth::Helpers::BuildWorkspace).to receive(:verifier_available?).and_return(available)
        expect(builder).not_to receive(:scaffold_stage)
        result = client.build_extension(proposal_id: proposal_id, force: true)
        expect(result).to include(success: false, error: :not_approved, proposal: include(status: :rejected))
        expect(client.build_status(proposal_id: proposal_id)).to include(status: :rejected)
      end
    end

    it 'stops the remaining stages when an operator rejects a running build' do
      client = Legion::Extensions::MindGrowth::Client.new
      allow(builder).to receive(:scaffold_stage) do
        client.reject_proposal(proposal_id: proposal_id)
        { success: true, stage: :scaffold }
      end
      expect(builder).not_to receive(:implement_stage)
      expect(builder).not_to receive(:register_stage)
      result = client.build_extension(proposal_id: proposal_id)
      expect(result).to include(success: false, error: :not_approved, proposal: include(status: :rejected))
      expect(client.build_status(proposal_id: proposal_id)).to include(status: :rejected)
    end

    it 'returns not_found for unknown proposal_id' do
      result = builder.build_extension(proposal_id: 'nonexistent')
      expect(result[:success]).to be false
      expect(result[:error]).to eq(:not_found)
    end

    it 'fails when no build dependencies are present' do
      result = builder.build_extension(proposal_id: proposal_id)
      expect(result[:success]).to be false
    end

    it 'returns pipeline hash' do
      result = builder.build_extension(proposal_id: proposal_id)
      expect(result[:pipeline]).to be_a(Hash)
      expect(result[:pipeline][:stage]).to eq(:failed)
    end

    it 'returns proposal hash' do
      result = builder.build_extension(proposal_id: proposal_id)
      expect(result[:proposal]).to be_a(Hash)
    end

    it 'transitions the proposal to :build_failed when dependencies are unavailable' do
      builder.build_extension(proposal_id: proposal_id)
      list = Legion::Extensions::MindGrowth::Runners::Proposer.list_proposals
      p = list[:proposals].find { |pr| pr[:id] == proposal_id }
      expect(p[:status]).to eq(:build_failed)
    end

    it 'retains unavailable stage reasons without grading a category on missing dependencies' do
      client = Legion::Extensions::MindGrowth::Client.new
      expected = { stage: :scaffold, reason: :codegen_unavailable }
      allow(builder).to receive_messages(codegen_available?: false, implementation_targets: [])
      3.times do |index|
        id = client.propose_concept(name: "lex-held-#{index}", category: :memory, enrich: false).dig(:proposal, :id)
        client.approve_proposal(proposal_id: id)
        result = client.build_extension(proposal_id: id)
        expect(result[:proposal]).to include(status: :build_failed, unavailable_stage: expected)
        cached = Legion::JSON.load(Legion::JSON.dump(result[:proposal]))
        reloaded = Legion::Extensions::MindGrowth::Helpers::ConceptProposal.from_h(cached)
        expect(reloaded.unavailable_stage).to eq(expected)
        reloaded.review!(decision: :approved)
        expect(reloaded.unavailable_stage).to be_nil
      end
      expect(client.session_report[:summary]).to include(recent_failed: [], recent_unavailable: all(include(unavailable_stage: expected)))
      expect(client.learning_extraction[:learnings]).to include(
        builds_attempted: 0, unavailable_builds: 3, category_stats: {}, failure_patterns: [], recommendations: []
      )
      expect(client.build_metrics).to include(failed: 0, unavailable_builds: 3)
    end

    it 'accepts optional base_path parameter' do
      result = builder.build_extension(proposal_id: proposal_id, base_path: '/tmp')
      expect(result[:proposal][:status]).to eq(:build_failed)
    end

    it 'ignores unknown keyword arguments' do
      expect { builder.build_extension(proposal_id: proposal_id, unknown: :value) }.not_to raise_error
    end
  end

  describe '.build_status' do
    it 'returns not_found for unknown proposal_id' do
      result = builder.build_status(proposal_id: 'nonexistent')
      expect(result[:success]).to be false
      expect(result[:error]).to eq(:not_found)
    end

    it 'returns status for existing proposal' do
      result = builder.build_status(proposal_id: proposal_id)
      expect(result[:success]).to be true
      expect(result[:name]).to eq('lex-buildable')
    end

    it 'returns current status symbol' do
      result = builder.build_status(proposal_id: proposal_id)
      expect(result[:status]).to be_a(Symbol)
    end
  end

  describe 'missing registration dependency' do
    include_context 'with completed implementation stages'
    include_context 'with completed checks'

    it 'does not report a complete pipeline without registering the extension' do
      allow(builder).to receive(:validate_stage).and_return(success: true, stage: :validate)
      result = builder.build_extension(proposal_id: proposal_id)
      pipeline = result[:pipeline]
      expect(pipeline[:errors]).to contain_exactly(include(stage: :register, reason: :registry_unavailable))
      expect(pipeline[:stage]).to eq(:failed)
    end
  end

  describe 'wired stages' do
    before do
      hide_const('Legion::Extensions::Codegen') if defined?(Legion::Extensions::Codegen)
      hide_const('Legion::Extensions::Exec') if defined?(Legion::Extensions::Exec)

      stub_const('Legion::Extensions::Agentic::Self::Metacognition::Runners::Registry', Module.new)
      allow(Legion::Extensions::Agentic::Self::Metacognition::Runners::Registry).to receive(:register_extension)
        .and_return({ success: true, name: 'lex-buildable', category: 'cognition' })
    end

    it 'does not register an empty build when only Self is present' do
      Dir.mktmpdir do |root|
        result = builder.build_extension(proposal_id: proposal_id, base_path: root)
        expect(result).to include(success: false, proposal: include(status: :build_failed, built_at: nil))
        expect(result[:pipeline]).to include(stage: :failed, artifacts: {})
        expect(result[:pipeline][:errors]).to contain_exactly(include(stage: :scaffold, reason: :codegen_unavailable))
        expect(Dir.children(root)).to be_empty
      end
      expect(Legion::Extensions::Agentic::Self::Metacognition::Runners::Registry).not_to have_received(:register_extension)
    end

    context 'without Exec' do
      include_context 'with completed implementation stages'

      it 'stops before validation and registration' do
        expect(builder).not_to receive(:validate_stage)
        result = builder.build_extension(proposal_id: proposal_id)
        expect(result).to include(success: false, proposal: include(status: :build_failed))
        expect(result[:pipeline][:errors]).to contain_exactly(include(stage: :test, reason: :exec_unavailable))
        expect(result[:pipeline][:artifacts].keys).to eq(%i[scaffold implement])
        expect(Legion::Extensions::Agentic::Self::Metacognition::Runners::Registry).not_to have_received(:register_extension)
      end
    end

    context 'without a validator' do
      include_context 'with completed implementation stages'
      include_context 'with completed checks'

      it 'requires the actual validation runner even if the scaffold runner is loaded' do
        stub_const('Legion::Extensions::Codegen::Runners::Generate', Module.new)
        result = builder.build_extension(proposal_id: proposal_id)
        expect(result[:pipeline][:errors]).to contain_exactly(include(stage: :validate, reason: :validation_unavailable))
        expect(Legion::Extensions::Agentic::Self::Metacognition::Runners::Registry).not_to have_received(:register_extension)
      end
    end

    describe 'scaffold_stage with codegen' do
      before do
        stub_const('Legion::Extensions::Codegen::Runners::Generate', Module.new)
        stub_const('Legion::Extensions::Codegen::Runners::Validate', Module.new)
        allow(Legion::Extensions::Codegen::Runners::Generate).to receive(:scaffold_extension)
          .and_return({ success: true, path: '/tmp/lex-buildable', files_created: 12, name: 'lex-buildable' })
        allow(Legion::Extensions::Codegen::Runners::Validate).to receive_messages(validate_structure: { valid: true, missing: [], present: %w[Gemfile] },
                                                                                  validate_gemspec:   {
                                                                                    valid: true, issues: []
                                                                                  })
      end

      it 'delegates scaffold to codegen' do
        builder.build_extension(proposal_id: proposal_id, base_path: '/tmp')
        expect(Legion::Extensions::Codegen::Runners::Generate).to have_received(:scaffold_extension)
          .with(hash_including(name: 'buildable', module_name: anything, base_path: '/tmp'))
      end

      it 'passes proposal fields to codegen' do
        builder.build_extension(proposal_id: proposal_id, base_path: '/tmp')
        expect(Legion::Extensions::Codegen::Runners::Generate).to have_received(:scaffold_extension)
          .with(hash_including(description: 'a buildable proposal', category: :cognition))
      end

      it 'strips lex- prefix from name before passing to codegen' do
        builder.build_extension(proposal_id: proposal_id, base_path: '/tmp')
        expect(Legion::Extensions::Codegen::Runners::Generate).to have_received(:scaffold_extension)
          .with(hash_including(name: 'buildable'))
      end

      it 'requires implementation targets after a successful scaffold' do
        allow(builder).to receive(:implementation_targets).and_return([])
        expect(builder).not_to receive(:implement_file)
        result = builder.build_extension(proposal_id: proposal_id)
        expect(result[:pipeline][:errors]).to contain_exactly(include(stage: :implement, reason: :no_targets))
        expect(result[:pipeline][:artifacts].keys).to eq([:scaffold])
      end

      it 'requires an available implementation service' do
        allow(builder).to receive_messages(implementation_targets: ['fixture.rb'], llm_connected?: false)
        expect(builder).not_to receive(:implement_file)
        result = builder.build_extension(proposal_id: proposal_id)
        expect(result[:pipeline][:errors]).to contain_exactly(include(stage: :implement, reason: :implementation_unavailable))
      end

      it 'uses one configured attempt without changing the next build' do
        generate = Legion::Extensions::Codegen::Runners::Generate
        allow(generate).to receive(:scaffold_extension).and_return(success: false, error: 'unavailable')
        Legion::Settings.with_overlay(extensions: { mind_growth: { build: { max_fix_attempts: 1 } } }) do
          result = builder.build_extension(proposal_id: proposal_id)
          expect(result[:pipeline]).to include(stage: :failed, errors: [include(stage: :scaffold)])
          expect(generate).to have_received(:scaffold_extension).once
        end
        result = builder.build_extension(proposal_id: proposal_id)
        expect(result[:pipeline][:errors].length).to eq(3)
        expect(generate).to have_received(:scaffold_extension).exactly(4).times
      end

      it 'rejects an invalid budget before transitioning the proposal or invoking codegen' do
        Legion::Settings.with_overlay(extensions: { mind_growth: { build: { timeout_ms: 0 } } }) do
          expect { builder.build_extension(proposal_id: proposal_id) }.to raise_error(ArgumentError, /build.timeout_ms/)
        end
        expect(Legion::Extensions::Codegen::Runners::Generate).not_to have_received(:scaffold_extension)
        expect(builder.build_status(proposal_id: proposal_id)[:status]).to eq(:proposed)
      end

      it 'pipeline fails when scaffold fails' do
        allow(Legion::Extensions::Codegen::Runners::Generate).to receive(:scaffold_extension)
          .and_return({ success: false, error: 'disk full' })
        result = builder.build_extension(proposal_id: proposal_id, base_path: '/tmp')
        expect(result[:success]).to be false
        expect(result[:pipeline][:errors]).not_to be_empty
      end
    end

    describe 'test_stage with exec' do
      include_context 'with completed implementation stages'

      before do
        stub_const('Legion::Extensions::Exec::Runners::Bundler', Module.new)
        allow(Legion::Extensions::Exec::Runners::Bundler).to receive_messages(
          install:      { success: true, stdout: '', stderr: '', exit_code: 0 },
          exec_rspec:   { success: true, parsed: { examples: 10, failures: 0, pending: 0, passed: 10 } },
          exec_rubocop: { success: true, parsed: { files: 5, offenses: 0, clean: true } }
        )
      end

      it 'runs install, rspec, and rubocop' do
        builder.build_extension(proposal_id: proposal_id, base_path: '/tmp')
        expect(Legion::Extensions::Exec::Runners::Bundler).to have_received(:install)
        expect(Legion::Extensions::Exec::Runners::Bundler).to have_received(:exec_rspec)
        expect(Legion::Extensions::Exec::Runners::Bundler).to have_received(:exec_rubocop)
      end

      it 'pipeline fails when rspec has failures' do
        allow(Legion::Extensions::Exec::Runners::Bundler).to receive(:exec_rspec)
          .and_return({ success: true, parsed: { examples: 10, failures: 2, pending: 0, passed: 8 } })
        result = builder.build_extension(proposal_id: proposal_id, base_path: '/tmp')
        expect(result[:pipeline][:errors].first).to include(stage: :test, error: a_string_including('rspec'))
        expect(result[:proposal]).to include(status: :build_failed, unavailable_stage: nil)
        client = Legion::Extensions::MindGrowth::Client.new
        expect(client.learning_extraction[:learnings]).to include(
          builds_attempted: 1, unavailable_builds: 0, build_failure_rate: 1.0, failure_patterns: [include(failure_count: 1)]
        )
        expect(client.build_metrics).to include(failed: 1, unavailable_builds: 0)
      end

      it 'requires at least one executed passing example and no failures' do
        [nil, {}, { examples: 0, failures: 0, pending: 0, passed: true },
         { examples: 6, failures: 0, pending: 6, passed: true }, { examples: 3, failures: 0, pending: 0, passed: false },
         { examples: 2, pending: 0, passed: true }, { examples: 2, failures: 0, pending: -1, passed: true }].each do |parsed|
          allow(Legion::Extensions::Exec::Runners::Bundler).to receive(:exec_rspec).and_return(success: true, parsed: parsed)
          result = builder.build_extension(proposal_id: proposal_id)
          expect(result[:pipeline][:errors]).to contain_exactly(include(stage: :test, reason: :unverified_checks, error: a_string_including('rspec')))
          expect(result[:pipeline][:artifacts]).not_to have_key(:test)
        end
        expect(Legion::Extensions::Agentic::Self::Metacognition::Runners::Registry).not_to have_received(:register_extension)
      end

      it 'rejects unreported or contradictory RuboCop checks' do
        [nil, { clean: true }, { files: 5, offenses: 1, clean: true }, { files: 5, offenses: 0, clean: false }].each do |parsed|
          allow(Legion::Extensions::Exec::Runners::Bundler).to receive(:exec_rubocop).and_return(success: true, parsed: parsed)
          result = builder.build_extension(proposal_id: proposal_id)
          expect(result[:pipeline][:errors].first).to include(stage: :test, error: a_string_including('rubocop'))
        end
      end

      it 'pipeline fails when bundle install fails' do
        allow(Legion::Extensions::Exec::Runners::Bundler).to receive(:install)
          .and_return({ success: false, stderr: 'gem not found', exit_code: 1 })
        result = builder.build_extension(proposal_id: proposal_id, base_path: '/tmp')
        expect(result[:success]).to be false
      end

      it 'does not run rspec if install fails' do
        allow(Legion::Extensions::Exec::Runners::Bundler).to receive(:install)
          .and_return({ success: false, stderr: 'error', exit_code: 1 })
        builder.build_extension(proposal_id: proposal_id, base_path: '/tmp')
        expect(Legion::Extensions::Exec::Runners::Bundler).not_to have_received(:exec_rspec)
      end
    end

    describe 'validate_stage with codegen validators' do
      include_context 'with completed implementation stages'
      include_context 'with completed checks'

      before do
        stub_const('Legion::Extensions::Codegen::Runners::Generate', Module.new)
        stub_const('Legion::Extensions::Codegen::Runners::Validate', Module.new)
        allow(Legion::Extensions::Codegen::Runners::Generate).to receive(:scaffold_extension)
          .and_return({ success: true, path: '/tmp/lex-buildable', files_created: 12 })
        allow(Legion::Extensions::Codegen::Runners::Validate).to receive_messages(
          validate_structure: { valid: true, missing: [], present: %w[Gemfile .rubocop.yml] }, validate_gemspec: { valid: true, issues: [] }
        )
      end

      it 'calls structure and gemspec validators' do
        builder.build_extension(proposal_id: proposal_id, base_path: '/tmp')
        expect(Legion::Extensions::Codegen::Runners::Validate).to have_received(:validate_structure)
        expect(Legion::Extensions::Codegen::Runners::Validate).to have_received(:validate_gemspec)
      end

      it 'fails when structure is invalid' do
        allow(Legion::Extensions::Codegen::Runners::Validate).to receive(:validate_structure)
          .and_return({ valid: false, missing: ['Gemfile'], present: [] })
        result = builder.build_extension(proposal_id: proposal_id, base_path: '/tmp')
        expect(result[:success]).to be false
      end
    end

    describe 'register_stage with metacognition registry' do
      include_context 'with completed implementation stages'
      include_context 'with completed checks'

      before do
        allow(builder).to receive(:validate_stage).and_return(success: true, stage: :validate)
        stub_const('Legion::Extensions::Agentic::Self::Metacognition::Runners::Registry', Module.new)
        allow(Legion::Extensions::Agentic::Self::Metacognition::Runners::Registry).to receive(:register_extension)
          .and_return({ success: true, name: 'lex-buildable', category: 'cognition' })
      end

      it 'registers the extension' do
        builder.build_extension(proposal_id: proposal_id, base_path: '/tmp')
        expect(Legion::Extensions::Agentic::Self::Metacognition::Runners::Registry).to have_received(:register_extension)
          .with(hash_including(name: 'lex-buildable', category: 'cognition'))
      end

      it 'passes module_name and description' do
        builder.build_extension(proposal_id: proposal_id, base_path: '/tmp')
        expect(Legion::Extensions::Agentic::Self::Metacognition::Runners::Registry).to have_received(:register_extension)
          .with(hash_including(module_name: anything, description: 'a buildable proposal'))
      end
    end

    describe 'implement_stage with legion-llm' do
      let(:mock_response) { double('native reply', message: { content: "# frozen_string_literal: true\n\n{ success: true }\n" }) }
      let(:ext_dir) { File.join(Dir.tmpdir, "lex-mind-growth-llm-test-#{SecureRandom.hex(4)}") }

      before do
        llm_mod = Module.new do
          def self.started? = true
          def self.chat(**) = nil
        end
        stub_const('Legion::LLM', llm_mod)
        stub_const('Legion::LLM::LLMError', Class.new(StandardError))
        allow(Legion::LLM).to receive(:chat).and_return(mock_response)

        # Create a minimal scaffolded extension directory
        runner_dir = File.join(ext_dir, 'lex-buildable', 'lib', 'legion', 'extensions', 'buildable', 'runners')
        helper_dir = File.join(ext_dir, 'lex-buildable', 'lib', 'legion', 'extensions', 'buildable', 'helpers')
        FileUtils.mkdir_p(runner_dir)
        FileUtils.mkdir_p(helper_dir)
        File.write(File.join(runner_dir, 'example.rb'), "# frozen_string_literal: true\n\n{ success: true }\n")
        File.write(File.join(helper_dir, 'store.rb'), "# frozen_string_literal: true\n\nclass Store; end\n")
      end

      after { FileUtils.rm_rf(ext_dir) }

      it 'calls LLM for each target file' do
        expect(builder.log).to receive(:unknown).twice.with(a_string_including('operation=implement_with_model api=chat input_bytes=', proposal_id))
        builder.build_extension(proposal_id: proposal_id, base_path: ext_dir)
        expect(Legion::LLM).to have_received(:chat).twice
      end

      it 'passes system instructions to chat' do
        builder.build_extension(proposal_id: proposal_id, base_path: ext_dir)
        expect(Legion::LLM).to have_received(:chat)
          .at_least(:once) do |arguments|
            expect(arguments).to include(system: a_string_including('Ruby code generator'), debate: false)
            expect(arguments).not_to have_key(:tools)
            expect(arguments).not_to have_key(:tool_choice)
          end
      end

      it 'includes proposal description in prompt' do
        builder.build_extension(proposal_id: proposal_id, base_path: ext_dir)
        expect(Legion::LLM).to have_received(:chat)
          .with(hash_including(message: a_string_including('a buildable proposal'))).at_least(:once)
      end

      it 'writes LLM output back to files' do
        allow(mock_response).to receive(:message).and_return({ content: "# frozen_string_literal: true\n\n# implemented\n" })
        builder.build_extension(proposal_id: proposal_id, base_path: ext_dir)
        runner_path = File.join(ext_dir, 'lex-buildable', 'lib', 'legion', 'extensions', 'buildable', 'runners', 'example.rb')
        expect(File.read(runner_path)).to include('# implemented')
      end

      it 'handles native hash responses without requiring ask' do
        allow(Legion::LLM).to receive(:chat).and_return({ content: "# frozen_string_literal: true\n\n# native\n" })

        builder.build_extension(proposal_id: proposal_id, base_path: ext_dir)

        runner_path = File.join(ext_dir, 'lex-buildable', 'lib', 'legion', 'extensions', 'buildable', 'runners', 'example.rb')
        expect(File.read(runner_path)).to include('# native')
      end

      it 'leaves the original file intact when there is no implementation' do
        allow(mock_response).to receive(:message).and_return({ content: '  ' })
        path = File.join(ext_dir, 'lex-buildable', 'lib', 'legion', 'extensions', 'buildable', 'runners', 'example.rb')
        original = File.read(path)
        result = builder.build_extension(proposal_id: proposal_id, base_path: ext_dir)
        expect(result[:success]).to be(false)
        expect(result[:pipeline][:errors].first[:error]).to include('missing model implementation')
        expect(File.read(path)).to eq(original)
      end

      it 'extracts code from markdown fences' do
        fenced = "Here's the code:\n```ruby\n# frozen_string_literal: true\n\nreal_code\n```\n"
        allow(mock_response).to receive(:message).and_return({ content: fenced })
        builder.build_extension(proposal_id: proposal_id, base_path: ext_dir)
        runner_path = File.join(ext_dir, 'lex-buildable', 'lib', 'legion', 'extensions', 'buildable', 'runners', 'example.rb')
        content = File.read(runner_path)
        expect(content).to include('real_code')
        expect(content).not_to include('```')
      end

      it 'skips version.rb and client.rb' do
        version_dir = File.join(ext_dir, 'lex-buildable', 'lib', 'legion', 'extensions', 'buildable')
        File.write(File.join(version_dir, 'version.rb'), "VERSION = '0.1.0'\n")
        File.write(File.join(version_dir, 'client.rb'), "class Client; end\n")
        builder.build_extension(proposal_id: proposal_id, base_path: ext_dir)
        # Only runner/example.rb and helper/store.rb should be targets (2 calls)
        expect(Legion::LLM).to have_received(:chat).twice
      end

      it 'handles LLM errors gracefully' do
        failure = Timeout::Error.new('LLM timeout')
        allow(Legion::LLM).to receive(:chat).and_raise(failure)
        expect(builder.log).to receive(:unknown).exactly(6).times.with(a_string_including('operation=implement_with_model', proposal_id))
        expect(builder).to receive(:handle_exception).with(equal(failure), level: :warn, operation: :implement_with_model,
                                                           proposal_id: proposal_id).exactly(6).times
        result = builder.build_extension(proposal_id: proposal_id, base_path: ext_dir)
        expect(result[:pipeline][:errors]).not_to be_empty
      end

      it 'includes metaphor in prompt when present' do
        metaphor_id = Legion::Extensions::MindGrowth::Runners::Proposer.propose_concept(
          name: 'lex-metaphoric', category: :cognition, description: 'test metaphor', enrich: false
        )[:proposal][:id]
        proposal_obj = Legion::Extensions::MindGrowth::Runners::Proposer.get_proposal_object(metaphor_id)
        proposal_obj.instance_variable_set(:@metaphor, 'like a garden')

        runner_dir = File.join(ext_dir, 'lex-metaphoric', 'lib', 'legion', 'extensions', 'metaphoric', 'runners')
        FileUtils.mkdir_p(runner_dir)
        File.write(File.join(runner_dir, 'grow.rb'), "# stub\n")

        builder.build_extension(proposal_id: metaphor_id, base_path: ext_dir)
        expect(Legion::LLM).to have_received(:chat).with(hash_including(message: a_string_including('like a garden')))
      end
    end

    describe 'implement_stage with codegen FromGap' do
      include_context 'with completed checks'

      let(:ext_dir) { File.join(Dir.tmpdir, "lex-mind-growth-codegen-test-#{SecureRandom.hex(4)}") }
      let(:generated_code) { "# frozen_string_literal: true\n\nmodule Impl; end\n" }
      let(:from_gap_calls) { [] }

      before do
        calls = from_gap_calls
        from_gap_mod = Module.new do
          define_singleton_method(:implement_stub) do |file_path:, **kwargs|
            calls << { file_path: file_path, **kwargs }
            { success: true, code: "# frozen_string_literal: true\n\nmodule Impl; end\n", file_path: file_path }
          end
        end
        stub_const('Legion::Extensions::Codegen::Runners::FromGap', from_gap_mod)
        stub_const('Legion::Extensions::Codegen::Runners::Generate', Module.new)
        stub_const('Legion::Extensions::Codegen::Runners::Validate', Module.new)
        allow(Legion::Extensions::Codegen::Runners::Generate).to receive(:scaffold_extension)
          .and_return({ success: true, path: File.join(ext_dir, 'lex-buildable'), files_created: 12 })
        allow(Legion::Extensions::Codegen::Runners::Validate).to receive_messages(validate_structure: { valid: true, missing: [], present: %w[Gemfile] },
                                                                                  validate_gemspec:   {
                                                                                    valid: true, issues: []
                                                                                  })

        runner_dir = File.join(ext_dir, 'lex-buildable', 'lib', 'legion', 'extensions', 'buildable', 'runners')
        FileUtils.mkdir_p(runner_dir)
        File.write(File.join(runner_dir, 'example.rb'), "# stub\n")
      end

      after { FileUtils.rm_rf(ext_dir) }

      it 'delegates to FromGap.implement_stub without a Growth output cap' do
        builder.build_extension(proposal_id: proposal_id, base_path: ext_dir)
        expect(from_gap_calls.size).to eq(1)
        expect(from_gap_calls.first).to include(file_path: a_string_ending_with('example.rb'))
        expect(from_gap_calls.first).not_to have_key(:maximum_attempts)
        expect(from_gap_calls.first).not_to have_key(:max_tokens)
      end

      it 'forwards the configured local route without an output cap to FromGap through the public build' do
        route = { provider: :vllm, instance: :local, model: 'local-codegen' }
        Legion::Settings.with_overlay(extensions: { mind_growth: {
                                        local_verification: { enrollment: { route: route } },
                                        canary_limits:      { output_tokens: 65_536 }
                                      } }) do
          builder.build_extension(proposal_id: proposal_id, base_path: ext_dir)
        end

        expect(from_gap_calls).to include(include(file_path: a_string_ending_with('example.rb'),
                                                  provider: :vllm, instance: :local, model: 'local-codegen'))
        from_gap_calls.each do |call|
          expect(call).not_to have_key(:maximum_attempts)
          expect(call).not_to have_key(:max_tokens)
        end
      end

      it 'includes proposal context in call' do
        allow(Legion::Extensions::Codegen::Runners::FromGap).to receive(:implement_stub)
          .and_return({ success: true, code: generated_code, file_path: 'test.rb' })
        builder.build_extension(proposal_id: proposal_id, base_path: ext_dir)
        expect(Legion::Extensions::Codegen::Runners::FromGap).to have_received(:implement_stub)
          .with(hash_including(context: hash_including(name: 'lex-buildable', category: :cognition,
                                                       description: 'a buildable proposal')))
      end

      it 'writes approved code to disk' do
        builder.build_extension(proposal_id: proposal_id, base_path: ext_dir)
        runner_path = File.join(ext_dir, 'lex-buildable', 'lib', 'legion', 'extensions', 'buildable', 'runners', 'example.rb')
        expect(File.read(runner_path)).to include('module Impl')
      end

      it 'pipeline completes when FromGap succeeds' do
        result = builder.build_extension(proposal_id: proposal_id, base_path: ext_dir)
        expect(result[:pipeline][:stage]).to eq(:complete)
      end

      it 'pipeline fails when FromGap returns failure' do
        allow(Legion::Extensions::Codegen::Runners::FromGap).to receive(:implement_stub)
          .and_return({ success: false, reason: :llm_empty_response })
        result = builder.build_extension(proposal_id: proposal_id, base_path: ext_dir)
        expect(result[:pipeline][:errors]).not_to be_empty
      end

      it 'stops once on an unavailable model' do
        from_gap = Legion::Extensions::Codegen::Runners::FromGap
        allow(from_gap).to receive(:implement_stub).and_return(success: false, reason: :llm_unavailable)
        result = builder.build_extension(proposal_id: proposal_id, base_path: ext_dir)
        expect(result[:pipeline][:errors]).to contain_exactly(include(stage: :implement, reason: :llm_unavailable))
        expect(from_gap).to have_received(:implement_stub).once
        expect(Legion::Extensions::Exec::Runners::Bundler).not_to have_received(:install)
      end

      it 'does not replace a stub with an empty implementation' do
        allow(Legion::Extensions::Codegen::Runners::FromGap).to receive(:implement_stub).and_return(success: true, code: ' ')
        result = builder.build_extension(proposal_id: proposal_id, base_path: ext_dir)
        expect(result[:pipeline][:errors].first[:error]).to include('missing model implementation')
        expect(File.read(File.join(ext_dir, 'lex-buildable', 'lib', 'legion', 'extensions', 'buildable', 'runners', 'example.rb'))).to eq("# stub\n")
      end
    end

    describe 'implement_stage with codegen + eval' do
      include_context 'with completed checks'

      let(:ext_dir) { File.join(Dir.tmpdir, "lex-mind-growth-eval-test-#{SecureRandom.hex(4)}") }
      let(:generated_code) { "# frozen_string_literal: true\n\nmodule Reviewed; end\n" }

      before do
        from_gap_mod = Module.new do
          def self.implement_stub(file_path:, **)
            { success: true, code: "# frozen_string_literal: true\n\nmodule Reviewed; end\n", file_path: file_path }
          end
        end
        stub_const('Legion::Extensions::Codegen::Runners::FromGap', from_gap_mod)
        stub_const('Legion::Extensions::Codegen::Runners::Generate', Module.new)
        stub_const('Legion::Extensions::Codegen::Runners::Validate', Module.new)
        stub_const('Legion::Extensions::Eval::Runners::CodeReview', Module.new)
        allow(Legion::Extensions::Codegen::Runners::Generate).to receive(:scaffold_extension)
          .and_return({ success: true, path: File.join(ext_dir, 'lex-buildable'), files_created: 12 })
        allow(Legion::Extensions::Codegen::Runners::Validate).to receive_messages(validate_structure: { valid: true, missing: [], present: %w[Gemfile] },
                                                                                  validate_gemspec:   {
                                                                                    valid: true, issues: []
                                                                                  })

        runner_dir = File.join(ext_dir, 'lex-buildable', 'lib', 'legion', 'extensions', 'buildable', 'runners')
        FileUtils.mkdir_p(runner_dir)
        File.write(File.join(runner_dir, 'example.rb'), "# stub\n")
      end

      after { FileUtils.rm_rf(ext_dir) }

      it 'validates code through CodeReview before writing' do
        allow(Legion::Extensions::Eval::Runners::CodeReview).to receive(:review_generated)
          .and_return({ passed: true, verdict: :approve })
        builder.build_extension(proposal_id: proposal_id, base_path: ext_dir)
        expect(Legion::Extensions::Eval::Runners::CodeReview).to have_received(:review_generated)
          .with(hash_including(code: a_string_including('module Reviewed'), context: { source: :mind_growth }))
      end

      it 'writes when review approves' do
        allow(Legion::Extensions::Eval::Runners::CodeReview).to receive(:review_generated)
          .and_return({ passed: true, verdict: :approve })
        result = builder.build_extension(proposal_id: proposal_id, base_path: ext_dir)
        expect(result[:pipeline][:stage]).to eq(:complete)
        runner_path = File.join(ext_dir, 'lex-buildable', 'lib', 'legion', 'extensions', 'buildable', 'runners', 'example.rb')
        expect(File.read(runner_path)).to include('module Reviewed')
      end

      it 'does not write when review rejects' do
        allow(Legion::Extensions::Eval::Runners::CodeReview).to receive(:review_generated)
          .and_return({ passed: false, verdict: :reject, issues: ['unsafe eval'] })
        result = builder.build_extension(proposal_id: proposal_id, base_path: ext_dir)
        expect(result[:pipeline][:errors]).not_to be_empty
        runner_path = File.join(ext_dir, 'lex-buildable', 'lib', 'legion', 'extensions', 'buildable', 'runners', 'example.rb')
        expect(File.read(runner_path)).to eq("# stub\n")
      end

      it 'does not accept a contradictory revision response from an earlier reviewer' do
        allow(Legion::Extensions::Eval::Runners::CodeReview).to receive(:review_generated)
          .and_return({ passed: true, verdict: 'revise', issues: ['incomplete'] })
        result = builder.build_extension(proposal_id: proposal_id, base_path: ext_dir)
        expect(result[:pipeline][:errors].first[:error]).to include('review revise: incomplete')
        expect(Legion::Extensions::Exec::Runners::Bundler).not_to have_received(:install)
      end
    end

    describe 'implement_stage fallback (no FromGap)' do
      let(:mock_response) { double('native reply', message: { content: "# frozen_string_literal: true\n\n{ success: true }\n" }) }
      let(:ext_dir) { File.join(Dir.tmpdir, "lex-mind-growth-fallback-test-#{SecureRandom.hex(4)}") }

      before do
        hide_const('Legion::Extensions::Codegen') if defined?(Legion::Extensions::Codegen)
        hide_const('Legion::Extensions::Exec') if defined?(Legion::Extensions::Exec)

        llm_mod = Module.new do
          def self.started? = true
          def self.chat(**) = nil
        end
        stub_const('Legion::LLM', llm_mod)
        stub_const('Legion::LLM::LLMError', Class.new(StandardError))
        allow(Legion::LLM).to receive(:chat).and_return(mock_response)

        runner_dir = File.join(ext_dir, 'lex-buildable', 'lib', 'legion', 'extensions', 'buildable', 'runners')
        FileUtils.mkdir_p(runner_dir)
        File.write(File.join(runner_dir, 'example.rb'), "# stub\n")
      end

      after { FileUtils.rm_rf(ext_dir) }

      it 'uses the native model when codegen is unavailable' do
        result = builder.build_extension(proposal_id: proposal_id, base_path: ext_dir)
        expect(result[:pipeline][:artifacts][:scaffold]).to include(source: :existing, existing_files: 1, files: 0)
        expect(result[:pipeline][:errors]).to contain_exactly(include(stage: :test, reason: :exec_unavailable))
        expect(Legion::LLM).to have_received(:chat).at_least(:once)
      end

      it 'writes native model output to files without codegen' do
        builder.build_extension(proposal_id: proposal_id, base_path: ext_dir)
        runner_path = File.join(ext_dir, 'lex-buildable', 'lib', 'legion', 'extensions', 'buildable', 'runners', 'example.rb')
        expect(File.read(runner_path)).to include('success: true')
      end
    end

    describe 'full wired pipeline' do
      before do
        allow(builder).to receive_messages(implementation_targets: ['fixture.rb'], llm_connected?: true, implement_file: { success: true })
        stub_const('Legion::Extensions::Codegen::Runners::Generate', Module.new)
        stub_const('Legion::Extensions::Codegen::Runners::Validate', Module.new)
        stub_const('Legion::Extensions::Exec::Runners::Bundler', Module.new)
        stub_const('Legion::Extensions::Agentic::Self::Metacognition::Runners::Registry', Module.new)

        allow(Legion::Extensions::Codegen::Runners::Generate).to receive(:scaffold_extension)
          .and_return({ success: true, path: '/tmp/lex-buildable', files_created: 12 })
        allow(Legion::Extensions::Exec::Runners::Bundler).to receive_messages(
          install:      { success: true },
          exec_rspec:   { success: true, parsed: { examples: 5, failures: 0, pending: 0, passed: 5 } },
          exec_rubocop: { success: true, parsed: { files: 3, offenses: 0, clean: true } }
        )
        allow(Legion::Extensions::Codegen::Runners::Validate).to receive_messages(validate_structure: { valid: true, missing: [], present: %w[Gemfile] },
                                                                                  validate_gemspec:   {
                                                                                    valid: true, issues: []
                                                                                  })
        allow(Legion::Extensions::Agentic::Self::Metacognition::Runners::Registry).to receive(:register_extension)
          .and_return({ success: true, name: 'lex-buildable' })
      end

      it 'completes all stages successfully' do
        result = builder.build_extension(proposal_id: proposal_id, base_path: '/tmp')
        expect(result[:success]).to be true
        expect(result[:pipeline][:stage]).to eq(:complete)
        expect(result[:pipeline][:errors]).to be_empty
        expect(result[:pipeline][:artifacts].keys).to eq(%i[scaffold implement test validate register])
        expect(result[:pipeline][:artifacts][:implement]).to include(files_implemented: 1)
      end

      it 'transitions the client proposal to :passing after all five stages' do
        client = Legion::Extensions::MindGrowth::Client.new
        expect(client.build_extension(proposal_id: proposal_id, base_path: '/tmp')).to include(success: true)
        expect(client.build_status(proposal_id: proposal_id)).to include(status: :passing)
        proposal = Legion::Extensions::MindGrowth::Runners::Proposer.get_proposal_object(proposal_id)
        expect(proposal.status).to eq(:passing)
      end
    end
  end
end
