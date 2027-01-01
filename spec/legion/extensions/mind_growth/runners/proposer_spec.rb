# frozen_string_literal: true

require 'tmpdir'
require 'ripper'
require 'open3'
require 'rbconfig'

RSpec.describe Legion::Extensions::MindGrowth::Runners::Proposer do
  subject(:proposer) { described_class }

  # Reset the memoized proposal store between examples
  before { proposer.instance_variable_get(:@proposal_store).set(nil) }

  it 'does not lose a proposal if an older initial cache read finishes last' do
    persistence = Legion::Extensions::MindGrowth::Helpers::ProposalPersistence
    reader = instance_double(persistence, save_proposal: true)
    allow(persistence).to receive(:new).and_return(reader)
    ready = Queue.new
    release = Queue.new
    first_read = Concurrent::AtomicBoolean.new(true)
    allow(reader).to receive(:load_all_proposals) do
      if first_read.make_false
        ready << true
        raise 'cache read was not released' unless release.pop(timeout: 5)
      end
      {}
    end
    first = Thread.new { proposer.propose_concept(name: 'lex-first', enrich: false) }
    begin
      expect(ready.pop(timeout: 2)).to be(true)
      second = Thread.new { proposer.propose_concept(name: 'lex-second', enrich: false) }
      expect(second.join(2)).to be(second)
    ensure
      release << true
      first.value
      second&.value
    end
    expect(proposer.list_proposals[:proposals].map { |record| record[:name] }).to contain_exactly('lex-first', 'lex-second')
  end

  describe '.analyze_gaps' do
    it 'returns success: true' do
      result = proposer.analyze_gaps
      expect(result[:success]).to be true
    end

    it 'returns models array' do
      result = proposer.analyze_gaps
      expect(result[:models]).to be_an(Array)
    end

    it 'returns recommendations array' do
      result = proposer.analyze_gaps
      expect(result[:recommendations]).to be_an(Array)
    end

    it 'accepts existing_extensions parameter' do
      result = proposer.analyze_gaps(existing_extensions: %i[attention memory])
      expect(result[:success]).to be true
    end

    it 'limits recommendations to 10' do
      result = proposer.analyze_gaps(existing_extensions: [])
      expect(result[:recommendations].size).to be <= 10
    end

    it 'does not propose capabilities present in the consolidated inventory' do
      stub_const('Legion::Extensions::Agentic::Self::Metacognition::Helpers::Constants::SUBSYSTEMS',
                 %i[attention working_memory executive_function])

      result = proposer.analyze_gaps

      expect(result[:recommendations]).not_to include(:attention, :working_memory, :executive_function)
      memory = result[:models].find { |model| model[:model] == :working_memory }
      expect(memory[:coverage]).to eq(0.6)
    end

    it 'ignores unknown keyword arguments' do
      expect { proposer.analyze_gaps(unknown_key: true) }.not_to raise_error
    end
  end

  describe '.propose_concept' do
    context 'with an operator declaration and enrichment disabled' do
      let(:helpers) { [{ name: 'state', methods: [{ name: 'remember', params: %w[key value] }] }] }
      let(:runners) { [{ name: 'observe', params: ['value'] }] }
      let(:declaration) { { helpers: helpers, runner_methods: runners } }

      it 'retains declarative interfaces without invoking enrichment or granting approval' do
        expect(proposer).not_to receive(:enrich_proposal)
        expect(proposer).not_to receive(:model_json)
        result = proposer.propose_concept(name: 'lex-declared', category: :cognition, enrich: false, **declaration)
        expect(result).to include(success: true)
        expect(result[:proposal]).to include(helpers: helpers, runner_methods: runners, status: :proposed, manual_decision: nil, scores: {})
        helpers.first[:methods].first[:params] << 'later'
        runners.first[:params] << 'later'
        stored = proposer.get_proposal_object(result[:proposal][:id])
        expect(stored.helpers.first[:methods].first[:params]).to eq(%w[key value])
        expect(stored.runner_methods.first[:params]).to eq(['value'])
      end

      it 'supplies actual implementation targets to the ordinary Codegen scaffold' do
        result = proposer.propose_concept(name: 'lex-declared', category: :cognition, enrich: false, **declaration)
        expect(result).to include(success: true)
        proposal = result.fetch(:proposal)
        Dir.mktmpdir('declared-scaffold', Etc.systmpdir) do |directory|
          request = proposal.slice(:module_name, :description, :category, :helpers, :runner_methods).merge(
            name: proposal[:name].delete_prefix('lex-'), base_path: directory
          )
          child = <<~RUBY
            require 'legion/json'
            require 'legion/extensions/codegen/runners/generate'
            result = Legion::Extensions::Codegen::Runners::Generate.scaffold_extension(**Legion::JSON.load(STDIN.read))
            abort(result[:error].to_s) unless result[:success] == true
          RUBY
          _output, error, status = Open3.capture3(RbConfig.ruby, '-rbundler/setup', '-e', child, stdin_data: Legion::JSON.dump(request))
          expect(status.success?).to be(true), error
          root = File.join(directory, 'lex-declared')
          helper = File.read(File.join(root, 'lib/legion/extensions/declared/helpers/state.rb'))
          runner = File.read(File.join(root, 'lib/legion/extensions/declared/runners/observe.rb'))
          expect(helper).to include('def remember(key:, value:, **)')
          expect(runner).to include('def observe(value:, **)')
          expect(Ripper.sexp(helper)).not_to be_nil
          expect(Ripper.sexp(runner)).not_to be_nil
          expect(proposal[:status]).to eq(:proposed)
        end
      end

      it 'requires an explicit enrichment-off choice and a nonempty declaration' do
        expect(proposer).not_to receive(:enrich_proposal)
        [nil, true].each do |enrich|
          expect(proposer.propose_concept(name: 'lex-undeclared-control', enrich: enrich, **declaration)).to include(
            success: false, error: :invalid_declaration
          )
        end
        expect(proposer.propose_concept(name: 'lex-empty', enrich: false, helpers: [], runner_methods: [])).to include(
          success: false, error: :invalid_declaration
        )
        expect(proposer.list_proposals[:count]).to eq(0)
      end

      it 'accepts JSON-style keys and optional empty parameter and helper-method lists' do
        result = proposer.propose_concept(name: 'lex-json-shape', enrich: false,
                                          helpers: [{ 'name' => 'state' }], runner_methods: [{ 'name' => 'observe' }])
        expect(result).to include(success: true)
        expect(result[:proposal]).to include(helpers: [{ name: 'state', methods: [] }], runner_methods: [{ name: 'observe', params: [] }])
      end

      it 'rejects unsupported source, permission, path and parameter syntax before recording a proposal' do
        invalid = [
          { runner_methods: [{ name: 'observe', params: ['value: nil'] }] },
          { runner_methods: [{ name: 'observe', params: ['value = 1'] }] },
          { runner_methods: [{ name: 'observe', params: ['**options'] }] },
          { runner_methods: [{ name: 'observe', params: ['class'] }] },
          { runner_methods: [{ name: 'observe', params: %w[value value] }] },
          { runner_methods: [{ name: '../observe', params: [] }] },
          { runner_methods: [{ name: 'observe', code: 'untrusted source' }] },
          { runner_methods: [{ name: 'observe', remote_invocable: true }] },
          { helpers: [{ name: 'state', path: '/other/project' }] },
          { helpers: [{ name: 'state', methods: [{ name: 'read', source: 'untrusted source' }] }] },
          { helpers: [{ name: 'state' }, { name: 'state' }] },
          { runner_methods: [{ name: 'observe' }, { name: 'observe' }] },
          { helpers: [{ name: 'state', methods: [{ name: 'read' }, { name: 'read' }] }] },
          { runner_methods: {} }
        ]
        expect(proposer).not_to receive(:enrich_proposal)
        invalid.each do |change|
          expect(proposer.propose_concept(name: 'lex-invalid-declaration', enrich: false, **declaration.merge(change))).to include(
            success: false, error: :invalid_declaration
          )
        end
        expect(proposer.list_proposals[:count]).to eq(0)
      end

      it 'retains the existing empty declaration behavior when neither field is supplied' do
        result = proposer.propose_concept(name: 'lex-legacy-declaration', enrich: false)
        expect(result).to include(success: true)
        expect(result[:proposal]).to include(helpers: [], runner_methods: [], status: :proposed)
      end

      it 'makes no semantic model call on a populated store while retaining exact-name rejection and invalid-input refusal' do
        expect(proposer).not_to receive(:check_redundancy_with_llm)
        expect(proposer).not_to receive(:model_json)
        first = proposer.propose_concept(name: 'lex-declared-first', enrich: false, **declaration)
        expect(first).to include(success: true)
        expect(proposer.propose_concept(name: 'lex-declared-second', enrich: false, **declaration)).to include(success: true)
        expect(proposer.propose_concept(name: 'lex-declared-first', enrich: false, **declaration)).to include(
          success: false, error: :redundant, similar_to: 'lex-declared-first', score: 1.0
        )
        expect(proposer.propose_concept(name: 'lex-declared-invalid', enrich: true, **declaration)).to include(
          success: false, error: :invalid_declaration
        )
        expect(proposer.list_proposals[:count]).to eq(2)
      end

      it 'preserves semantic redundancy screening for legacy non-declarative enrichment-off calls' do
        expect(proposer.propose_concept(name: 'lex-legacy-first', enrich: false)).to include(success: true)
        expect(proposer).to receive(:check_redundancy_with_llm).with('lex-legacy-second', 'Legacy behavior.', an_instance_of(Array)).and_return(
          { redundant: true, similar_to: 'lex-legacy-first', score: 0.95 }
        )
        expect(proposer.propose_concept(name: 'lex-legacy-second', description: 'Legacy behavior.', enrich: false)).to include(
          success: false, error: :redundant, similar_to: 'lex-legacy-first', score: 0.95
        )
        expect(proposer.list_proposals[:count]).to eq(1)
      end
    end

    it 'returns success: true' do
      result = proposer.propose_concept(name: 'lex-test', category: :cognition, description: 'test')
      expect(result[:success]).to be true
    end

    it 'includes proposal hash' do
      result = proposer.propose_concept(name: 'lex-test', category: :cognition, description: 'test')
      expect(result[:proposal]).to be_a(Hash)
      expect(result[:proposal][:id]).to be_a(String)
    end

    it 'uses provided name' do
      result = proposer.propose_concept(name: 'lex-custom', category: :cognition, description: 'test')
      expect(result[:proposal][:name]).to eq('lex-custom')
    end

    it 'generates a name when none provided' do
      result = proposer.propose_concept(category: :cognition, description: 'test')
      expect(result[:proposal][:name]).to start_with('lex-')
    end

    it 'uses provided category' do
      result = proposer.propose_concept(name: 'lex-cat', category: :safety, description: 'test')
      expect(result[:proposal][:category]).to eq(:safety)
    end

    it 'falls back to suggested category when none given' do
      result = proposer.propose_concept(description: 'auto category')
      expect(Legion::Extensions::MindGrowth::Helpers::Constants::CATEGORIES).to include(result[:proposal][:category])
    end

    it 'suggests the most underrepresented category based on target distribution' do
      # With no proposals, cognition has the highest target (0.30) so it gets suggested
      result = proposer.propose_concept(description: 'first auto')
      expect(result[:proposal][:category]).to eq(:cognition)
    end

    it 'shifts suggestion after filling a category' do
      3.times { proposer.propose_concept(category: :cognition, description: 'cog') }
      result = proposer.propose_concept(description: 'next auto')
      # cognition is now overrepresented relative to target, so it should suggest something else
      expect(result[:proposal][:category]).not_to eq(:cognition)
    end

    it 'stores proposal in the proposal store' do
      result = proposer.propose_concept(name: 'lex-stored', category: :cognition, description: 'test')
      id     = result[:proposal][:id]
      stats  = proposer.proposal_stats
      expect(stats[:stats][:total]).to eq(1)
      get_result = proposer.list_proposals
      expect(get_result[:proposals].map { |p| p[:id] }).to include(id)
    end

    it 'derives module_name correctly from lex- prefixed name' do
      result = proposer.propose_concept(name: 'lex-working-memory', category: :memory, description: 'test')
      expect(result[:proposal][:module_name]).to eq('WorkingMemory')
    end

    it 'derives module_name from non-lex name' do
      result = proposer.propose_concept(name: 'emotion-engine', category: :cognition, description: 'test')
      expect(result[:proposal][:module_name]).to eq('EmotionEngine')
    end

    it 'derives module_name for generated names' do
      result = proposer.propose_concept(category: :cognition, description: 'auto named')
      expect(result[:proposal][:module_name]).to be_a(String)
      expect(result[:proposal][:module_name]).not_to include('-')
    end

    context 'with LLM enrichment' do
      let(:enrichment_json) do
        Legion::JSON.dump({
                            metaphor:       'like a garden growing knowledge',
                            rationale:      'fills the working memory gap',
                            helpers:        [{ name: 'store', methods: [{ name: 'add', params: %w[key value] }] }],
                            runner_methods: [{ name: 'update', params: ['tick_results'], returns: 'status hash' }]
                          })
      end
      let(:mock_response) { double('native reply', message: { content: enrichment_json }) }

      before do
        llm_mod = Module.new do
          def self.started? = true
          def self.chat(**) = nil
        end
        stub_const('Legion::LLM', llm_mod)
        stub_const('Legion::LLM::LLMError', Class.new(StandardError))
        allow(Legion::LLM).to receive(:chat).and_return(mock_response)
      end

      it 'honors a disabled default for model enrichment and an explicit per-call opt-in' do
        allow(proposer.log).to receive(:unknown)
        Legion::Settings.with_overlay(extensions: { mind_growth: { proposals: { enrich: false } } }) do
          expect(proposer.propose_concept(name: 'lex-plain')[:proposal][:helpers]).to be_empty
          expect(Legion::LLM).not_to have_received(:chat)
          expect(proposer.log).not_to have_received(:unknown)
          proposer.instance_variable_get(:@proposal_store).set(nil)
          expect(proposer.propose_concept(name: 'lex-enriched', enrich: true)[:proposal][:helpers]).not_to be_empty
          expect(Legion::LLM).to have_received(:chat).once
          expect(proposer.log).to have_received(:unknown).once
        end
      end

      it 'marks each real proposal request immediately before dispatch with the operation and exact byte count' do
        markers = []
        sent = []
        allow(proposer.log).to receive(:unknown) { |line| markers << line }
        allow(Legion::LLM).to receive(:chat) do |message:, caller:, **|
          operation = { 'capability' => :enrich_proposal, 'validate' => :check_redundancy_with_llm, 'score' => :score_with_llm }.fetch(caller[:phase])
          expect(markers.size).to eq(sent.size + 1)
          expect(markers.last).to start_with("action=gaia_llm_call source=lex-mind-growth operation=#{operation} api=chat input_bytes=#{message.bytesize} ")
          expect(markers.last).not_to include('café')
          sent << operation
          { content: '{}' }
        end
        first = proposer.propose_concept(name: 'lex-first', description: 'café', enrich: true)
        proposer.propose_concept(name: 'lex-second', enrich: false)
        proposer.evaluate_proposal(proposal_id: first[:proposal][:id])
        expect(sent).to eq(%i[enrich_proposal check_redundancy_with_llm score_with_llm])
        expect(markers.size).to eq(sent.size)
        expect(markers.last).to include(first[:proposal][:id])
      end

      it 'emits no call marker when the service is stopped' do
        allow(Legion::LLM).to receive(:started?).and_return(false)
        expect(proposer.log).not_to receive(:unknown)
        proposer.propose_concept(name: 'lex-offline', enrich: true)
        expect(Legion::LLM).not_to have_received(:chat)
      end

      it 'populates helpers from LLM response' do
        result = proposer.propose_concept(name: 'lex-enriched', category: :cognition, description: 'enriched')
        expect(result[:proposal][:helpers]).not_to be_empty
        expect(result[:proposal][:helpers].first[:name]).to eq('store')
      end

      it 'populates runner_methods from LLM response' do
        result = proposer.propose_concept(name: 'lex-enriched', category: :cognition, description: 'enriched')
        expect(result[:proposal][:runner_methods]).not_to be_empty
        expect(result[:proposal][:runner_methods].first[:name]).to eq('update')
      end

      it 'populates metaphor from LLM response' do
        result = proposer.propose_concept(name: 'lex-enriched', category: :cognition, description: 'enriched')
        expect(result[:proposal][:metaphor]).to eq('like a garden growing knowledge')
      end

      it 'populates rationale from LLM response' do
        result = proposer.propose_concept(name: 'lex-enriched', category: :cognition, description: 'enriched')
        expect(result[:proposal][:rationale]).to eq('fills the working memory gap')
      end

      it 'handles native hash responses without requiring ask' do
        allow(Legion::LLM).to receive(:chat).and_return({ content: enrichment_json })

        result = proposer.propose_concept(name: 'lex-native', category: :cognition, description: 'native')

        expect(result[:proposal][:metaphor]).to eq('like a garden growing knowledge')
      end

      it 'handles LLM errors gracefully' do
        failure = Timeout::Error.new('timeout')
        allow(Legion::LLM).to receive(:chat).and_raise(failure)
        expect(proposer).to receive(:handle_exception).once.with(equal(failure), level: :warn, operation: :enrich_proposal, proposal_name: 'lex-fallback')
        result = proposer.propose_concept(name: 'lex-fallback', category: :cognition, description: 'test')
        expect(result[:success]).to be true
        expect(result[:proposal][:helpers]).to eq([])
      end

      it 'handles a typed model error once without issuing a second request' do
        failure = Legion::LLM::LLMError.new('no route')
        expect(Legion::LLM).to receive(:chat).once.and_raise(failure)
        expect(proposer).to receive(:handle_exception).once.with(equal(failure), level: :warn, operation: :enrich_proposal, proposal_name: 'lex-unavailable')
        expect(proposer.propose_concept(name: 'lex-unavailable')[:proposal][:helpers]).to be_empty
      end

      it 'propagates programming errors from the model API' do
        allow(Legion::LLM).to receive(:chat).and_raise(ArgumentError, 'unexpected keyword')
        expect { proposer.propose_concept(name: 'lex-typo') }.to raise_error(ArgumentError, 'unexpected keyword')
      end

      it 'discards invalid helper rows without reporting a fabricated exception' do
        allow(mock_response).to receive(:message).and_return({ content: '{"helpers":[null]}' })
        expect(proposer).not_to receive(:handle_exception)
        expect(proposer.propose_concept(name: 'lex-invalid')[:proposal][:helpers]).to eq([])
      end

      it 'handles malformed JSON gracefully' do
        expect(proposer).to receive(:handle_exception).once.with(an_instance_of(Legion::JSON::ParseError), level: :warn, operation: :enrich_proposal,
                                                                  proposal_name: 'lex-malformed')
        allow(mock_response).to receive(:message).and_return({ content: 'not json at all' })
        result = proposer.propose_concept(name: 'lex-malformed', category: :cognition, description: 'test')
        expect(result[:success]).to be true
        expect(result[:proposal][:helpers]).to eq([])
      end

      it 'extracts JSON from markdown fences' do
        fenced = "```json\n#{enrichment_json}\n```"
        allow(mock_response).to receive(:message).and_return({ content: fenced })
        result = proposer.propose_concept(name: 'lex-fenced', category: :cognition, description: 'test')
        expect(result[:proposal][:helpers]).not_to be_empty
      end
    end

    context 'without LLM' do
      it 'creates proposal with empty helpers when enrich: true but no LLM' do
        result = proposer.propose_concept(name: 'lex-nollm', category: :cognition, description: 'test')
        expect(result[:success]).to be true
        expect(result[:proposal][:helpers]).to eq([])
      end

      it 'skips enrichment when enrich: false' do
        result = proposer.propose_concept(name: 'lex-noenrich', category: :cognition, description: 'test', enrich: false)
        expect(result[:success]).to be true
        expect(result[:proposal][:helpers]).to eq([])
      end
    end

    context 'redundancy checking' do
      it 'rejects exact name duplicates' do
        proposer.propose_concept(name: 'lex-duplicate', category: :cognition, description: 'first')
        result = proposer.propose_concept(name: 'lex-duplicate', category: :cognition, description: 'second')
        expect(result[:success]).to be false
        expect(result[:error]).to eq(:redundant)
        expect(result[:similar_to]).to eq('lex-duplicate')
        expect(result[:score]).to eq(1.0)
      end

      it 'allows proposals with different names without LLM' do
        proposer.propose_concept(name: 'lex-alpha', category: :cognition, description: 'first')
        result = proposer.propose_concept(name: 'lex-beta', category: :cognition, description: 'second')
        expect(result[:success]).to be true
      end

      it 'allows first proposal without checking' do
        result = proposer.propose_concept(name: 'lex-first', category: :cognition, description: 'first')
        expect(result[:success]).to be true
      end

      context 'with LLM redundancy checking' do
        before do
          llm_mod = Module.new do
            def self.started? = true
            def self.chat(**) = nil
          end
          stub_const('Legion::LLM', llm_mod)
          stub_const('Legion::LLM::LLMError', Class.new(StandardError))
        end

        it 'rejects semantically redundant proposals' do
          proposer.propose_concept(name: 'lex-working-mem', category: :memory, description: 'working memory management', enrich: false)
          redundancy_json = Legion::JSON.dump({ redundant: true, similar_to: 'lex-working-mem', score: 0.92 })
          allow(Legion::LLM).to receive(:chat).and_return(double('native reply', message: { content: redundancy_json }))

          result = proposer.propose_concept(name: 'lex-work-memory', category: :memory, description: 'manages working memory')
          expect(result[:success]).to be false
          expect(result[:error]).to eq(:redundant)
          expect(result[:similar_to]).to eq('lex-working-mem')
          expect(result[:score]).to eq(0.92)
        end

        it 'allows non-redundant proposals detected by LLM' do
          proposer.propose_concept(name: 'lex-existing', category: :cognition, description: 'existing extension', enrich: false)
          not_redundant_json = Legion::JSON.dump({ redundant: false, similar_to: nil, score: 0.3 })
          allow(Legion::LLM).to receive(:chat).and_return(double('native reply', message: { content: not_redundant_json }))

          result = proposer.propose_concept(name: 'lex-novel', category: :memory, description: 'totally novel', enrich: false)
          expect(result[:success]).to be true
        end

        it 'handles native redundancy hash responses without requiring ask' do
          proposer.propose_concept(name: 'lex-native-base', category: :cognition, description: 'base', enrich: false)
          allow(Legion::LLM).to receive(:chat).and_return(
            { content: Legion::JSON.dump({ redundant: true, similar_to: 'lex-native-base', score: 0.9 }) }
          )

          result = proposer.propose_concept(name: 'lex-native-dup', category: :cognition, description: 'dup')

          expect(result[:success]).to be false
          expect(result[:error]).to eq(:redundant)
        end

        it 'uses one live threshold for the candidate prompt and verdict, preserving exact matches' do
          policy = { redundancy_threshold: 0.75, redundancy_candidate_limit: 1 }
          allow(Legion::LLM).to receive(:started?).and_return(false)
          proposer.propose_concept(name: 'lex-old', category: :memory, description: 'older task', enrich: false)
          proposer.propose_concept(name: 'lex-new', category: :memory, description: 'latest task', enrich: false)
          allow(Legion::LLM).to receive(:started?).and_return(true)
          prompts = []
          allow(Legion::LLM).to receive(:chat) do |message:, **|
            prompts << message
            policy[:redundancy_threshold] = 0.9
            { content: '{"score":0.75,"similar_to":"lex-new"}' }
          end

          Legion::Settings.with_overlay(extensions: { mind_growth: { proposals: policy } }) do
            args = { name: 'lex-near', category: :memory, description: 'similar', enrich: false }
            expect(proposer.propose_concept(**args)).to include(success: false, error: :redundant)
            expect(prompts.first).to include('>= 0.75 means redundant', 'lex-new')
            expect(prompts.first).not_to include('lex-old')
            expect(proposer.propose_concept(**args)).to include(success: true)
            expect(prompts.last).to include('>= 0.9 means redundant')
            expect(proposer.propose_concept(**args, name: 'lex-old')).to include(error: :redundant, score: 1.0)
            expect(prompts.size).to eq(2)
          end
        end

        it 'uses the default redundancy threshold for the cutoff' do
          proposer.propose_concept(name: 'lex-base', category: :cognition, description: 'base extension', enrich: false)
          below_threshold = Legion::JSON.dump({ redundant: false, similar_to: 'lex-base', score: 0.79 })
          allow(Legion::LLM).to receive(:chat).and_return(double('native reply', message: { content: below_threshold }))

          result = proposer.propose_concept(name: 'lex-similar', category: :cognition, description: 'similar', enrich: false)
          expect(result[:success]).to be true
        end

        it 'falls back to non-redundant when LLM returns malformed JSON' do
          proposer.propose_concept(name: 'lex-anchor', category: :cognition, description: 'anchor', enrich: false)
          allow(Legion::LLM).to receive(:chat).and_return(double('native reply', message: { content: 'not json' }))

          result = proposer.propose_concept(name: 'lex-different', category: :memory, description: 'different', enrich: false)
          expect(result[:success]).to be true
        end

        it 'falls back to non-redundant when LLM raises an error' do
          proposer.propose_concept(name: 'lex-safe', category: :cognition, description: 'safe', enrich: false)
          failure = Timeout::Error.new('timeout')
          allow(Legion::LLM).to receive(:chat).and_raise(failure)
          expect(proposer).to receive(:handle_exception).once.with(equal(failure), level: :warn, operation: :check_redundancy_with_llm,
                                                                    proposal_name: 'lex-new')

          result = proposer.propose_concept(name: 'lex-new', category: :memory, description: 'new', enrich: false)
          expect(result[:success]).to be true
        end

        it 'includes existing proposals in the redundancy prompt' do
          proposer.propose_concept(name: 'lex-ctx-test', category: :cognition, description: 'context test', enrich: false)
          not_redundant = Legion::JSON.dump({ redundant: false, similar_to: nil, score: 0.1 })
          allow(Legion::LLM).to receive(:chat).and_return(double('native reply', message: { content: not_redundant }))

          proposer.propose_concept(name: 'lex-check-ctx', category: :memory, description: 'check', enrich: false)
          expect(Legion::LLM).to have_received(:chat).with(hash_including(message: a_string_including('lex-ctx-test')))
          expect(Legion::LLM).to have_received(:chat).with(hash_including(message: a_string_including('context test')))
        end

        it 'parses redundancy from markdown-fenced JSON' do
          proposer.propose_concept(name: 'lex-fenced-base', category: :cognition, description: 'base', enrich: false)
          fenced = "```json\n#{Legion::JSON.dump({ redundant: true, similar_to: 'lex-fenced-base', score: 0.85 })}\n```"
          allow(Legion::LLM).to receive(:chat).and_return(double('native reply', message: { content: fenced }))

          result = proposer.propose_concept(name: 'lex-fenced-dup', category: :cognition, description: 'dup')
          expect(result[:success]).to be false
          expect(result[:error]).to eq(:redundant)
        end

        it 'clamps redundancy score to 0.0-1.0' do
          proposer.propose_concept(name: 'lex-clamp-base', category: :cognition, description: 'base', enrich: false)
          clamped = Legion::JSON.dump({ redundant: true, similar_to: 'lex-clamp-base', score: 1.5 })
          allow(Legion::LLM).to receive(:chat).and_return(double('native reply', message: { content: clamped }))

          result = proposer.propose_concept(name: 'lex-clamp-new', category: :cognition, description: 'new')
          expect(result[:success]).to be false
          expect(result[:score]).to eq(1.0)
        end

        it 'skips LLM check for exact name match (efficiency)' do
          proposer.propose_concept(name: 'lex-exact', category: :cognition, description: 'original', enrich: false)
          allow(Legion::LLM).to receive(:chat)
          result = proposer.propose_concept(name: 'lex-exact', category: :memory, description: 'different desc')
          expect(result[:error]).to eq(:redundant)
          expect(Legion::LLM).not_to have_received(:chat)
        end
      end
    end
  end

  describe '.evaluate_proposal' do
    let!(:proposal_id) do
      result = proposer.propose_concept(name: 'lex-eval', category: :cognition, description: 'to evaluate')
      result[:proposal][:id]
    end

    it 'returns not_found for unknown id' do
      result = proposer.evaluate_proposal(proposal_id: 'nonexistent')
      expect(result[:success]).to be false
      expect(result[:error]).to eq(:not_found)
    end

    it 'accepts an explicit zero fallback score without displacing supplied scores' do
      Legion::Settings.with_overlay(extensions: { mind_growth: { proposals: { fallback_score: 0 } } }) do
        evaluation = proposer.evaluate_proposal(proposal_id: proposal_id)
        expect(evaluation).to include(approved: false, auto_approved: false)
        expect(evaluation[:proposal][:scores].values.uniq).to eq([0])
        explicit = evaluation[:proposal][:scores].transform_values { 0.95 }
        expect(proposer.evaluate_proposal(proposal_id: proposal_id, scores: explicit)).to include(approved: true, auto_approved: true)
      end
    end

    it 'distinguishes identical fallback and supplied scores through cache restore and reevaluation' do
      allow(proposer).to receive(:llm_connected?).and_return(false)
      fallback = proposer.evaluate_proposal(proposal_id: proposal_id)
      expect(fallback).to include(approved: true, auto_approved: false)
      expect(fallback[:proposal]).to include(score_source: :fallback)

      persistence = Legion::Extensions::MindGrowth::Helpers::ProposalPersistence
      saved = Legion::JSON.load(Legion::JSON.dump(fallback[:proposal]))
      cache = instance_double(persistence, load_all_proposals: { proposal_id => saved }, save_proposal: true)
      allow(persistence).to receive(:new).and_return(cache)
      proposer.instance_variable_get(:@proposal_store).set(nil)
      restored = proposer.get_proposal_object(proposal_id)
      expect(restored).not_to be_passing_evaluation
      expect(restored).not_to be_auto_approvable
      expect(restored.score_source).to eq(:fallback)

      result = proposer.evaluate_proposal(proposal_id: proposal_id, scores: saved[:scores])
      expect(result[:proposal]).to include(score_source: :supplied, scores: saved[:scores])
      expect(restored).to be_passing_evaluation
    end

    it 'keeps the fallback below the original automatic floor even when a stricter threshold applies' do
      policy = { governance: { auto_approve_threshold: 0.95 }, proposals: { fallback_score: 0.92 } }
      Legion::Settings.with_overlay(extensions: { mind_growth: policy }) do
        expect { proposer.evaluate_proposal(proposal_id: proposal_id) }.to raise_error(ArgumentError, /fallback_score/)
      end
      expect(proposer.get_proposal_object(proposal_id).scores).to be_empty
    end

    it 'rejects an automatic approval fallback or invalid distribution before recording a proposal' do
      targets = Legion::Extensions::MindGrowth::Helpers::Constants::CATEGORIES.to_h { |category| [category, 0] }
      [{ fallback_score: 0.9 }, { fallback_score: -1 }, { enrich: 'false' }, { target_distribution: targets },
       { target_distribution: { unknown: 0.1 } }, { target_distribution: { safety: Float::NAN } }].each do |invalid|
        Legion::Settings.with_overlay(extensions: { mind_growth: { proposals: invalid } }) do
          expect { proposer.propose_concept(name: 'lex-invalid') }.to raise_error(ArgumentError, /proposals/)
        end
      end
      expect(proposer.list_proposals[:count]).to eq(1)
    end

    it 'evaluates with default scores' do
      result = proposer.evaluate_proposal(proposal_id: proposal_id)
      expect(result[:success]).to be true
    end

    it 'evaluates with provided scores' do
      scores = Legion::Extensions::MindGrowth::Helpers::Constants::EVALUATION_DIMENSIONS.to_h { |d| [d, 0.8] }
      result = proposer.evaluate_proposal(proposal_id: proposal_id, scores: scores)
      expect(result[:success]).to be true
      expect(result[:approved]).to be true
    end

    it 'rejects when scores are below threshold' do
      scores = Legion::Extensions::MindGrowth::Helpers::Constants::EVALUATION_DIMENSIONS.to_h { |d| [d, 0.4] }
      result = proposer.evaluate_proposal(proposal_id: proposal_id, scores: scores)
      expect(result[:approved]).to be false
    end

    it 'returns proposal hash' do
      result = proposer.evaluate_proposal(proposal_id: proposal_id)
      expect(result[:proposal]).to be_a(Hash)
    end

    it 'returns auto_approved: false with default scores' do
      result = proposer.evaluate_proposal(proposal_id: proposal_id)
      expect(result[:auto_approved]).to be false
    end

    it 'returns auto_approved: true when all scores meet auto-approve threshold' do
      high = Legion::Extensions::MindGrowth::Helpers::Constants::EVALUATION_DIMENSIONS.to_h { |d| [d, 0.95] }
      result = proposer.evaluate_proposal(proposal_id: proposal_id, scores: high)
      expect(result[:auto_approved]).to be true
    end

    it 'returns auto_approved: false when any score is below auto-approve threshold' do
      mixed = Legion::Extensions::MindGrowth::Helpers::Constants::EVALUATION_DIMENSIONS.to_h { |d| [d, 0.95] }
      mixed[:fit] = 0.85
      result = proposer.evaluate_proposal(proposal_id: proposal_id, scores: mixed)
      expect(result[:approved]).to be true
      expect(result[:auto_approved]).to be false
    end

    context 'with LLM scoring' do
      let(:score_json) do
        Legion::JSON.dump({ novelty: 0.85, fit: 0.75, cognitive_value: 0.80, implementability: 0.90, composability: 0.70 })
      end
      let(:mock_response) { double('native reply', message: { content: score_json }) }

      before do
        llm_mod = Module.new do
          def self.started? = true
          def self.chat(**) = nil
        end
        stub_const('Legion::LLM', llm_mod)
        stub_const('Legion::LLM::LLMError', Class.new(StandardError))
        allow(Legion::LLM).to receive(:chat).and_return(mock_response)
      end

      it 'uses LLM scores when no explicit scores provided' do
        result = proposer.evaluate_proposal(proposal_id: proposal_id)
        expect(result[:success]).to be true
        expect(result[:proposal][:score_source]).to eq(:model)
        expect(result[:proposal][:scores][:novelty]).to eq(0.85)
        expect(result[:proposal][:scores][:fit]).to eq(0.75)
      end

      it 'handles native score hash responses without requiring ask' do
        allow(Legion::LLM).to receive(:chat).and_return({ content: score_json })

        result = proposer.evaluate_proposal(proposal_id: proposal_id)

        expect(result[:proposal][:scores][:novelty]).to eq(0.85)
      end

      it 'approves when LLM scores are above threshold' do
        result = proposer.evaluate_proposal(proposal_id: proposal_id)
        expect(result[:approved]).to be true
      end

      it 'rejects when LLM scores are below threshold' do
        low_scores = Legion::JSON.dump({ novelty: 0.3, fit: 0.4, cognitive_value: 0.5, implementability: 0.2, composability: 0.1 })
        allow(mock_response).to receive(:message).and_return({ content: low_scores })
        result = proposer.evaluate_proposal(proposal_id: proposal_id)
        expect(result[:approved]).to be false
      end

      it 'clamps scores to 0.0-1.0 range' do
        out_of_range = Legion::JSON.dump({ novelty: 1.5, fit: -0.3, cognitive_value: 0.8, implementability: 2.0, composability: 0.7 })
        allow(mock_response).to receive(:message).and_return({ content: out_of_range })
        result = proposer.evaluate_proposal(proposal_id: proposal_id)
        expect(result[:proposal][:scores][:novelty]).to eq(1.0)
        expect(result[:proposal][:scores][:fit]).to eq(0.0)
        expect(result[:proposal][:scores][:implementability]).to eq(1.0)
      end

      it 'prefers explicit scores over LLM scores' do
        explicit = Legion::Extensions::MindGrowth::Helpers::Constants::EVALUATION_DIMENSIONS.to_h { |d| [d, 0.65] }
        result = proposer.evaluate_proposal(proposal_id: proposal_id, scores: explicit)
        expect(result[:proposal][:scores][:novelty]).to eq(0.65)
        expect(Legion::LLM).not_to have_received(:chat)
      end

      it 'falls back to defaults when LLM returns malformed JSON' do
        allow(mock_response).to receive(:message).and_return({ content: 'not valid json' })
        result = proposer.evaluate_proposal(proposal_id: proposal_id)
        expect(result[:success]).to be true
        expect(result[:proposal][:scores][:novelty]).to eq(0.7)
      end

      it 'falls back to defaults when LLM returns incomplete scores' do
        partial = Legion::JSON.dump({ novelty: 0.8, fit: 0.7 })
        allow(mock_response).to receive(:message).and_return({ content: partial })
        result = proposer.evaluate_proposal(proposal_id: proposal_id)
        expect(result[:proposal][:score_source]).to eq(:fallback)
        expect(result[:proposal][:scores][:novelty]).to eq(0.7)
      end

      it 'falls back to defaults when LLM raises an error' do
        failure = Timeout::Error.new('timeout')
        allow(Legion::LLM).to receive(:chat).and_raise(failure)
        expect(proposer).to receive(:handle_exception).once.with(equal(failure), level: :warn, operation: :score_with_llm, proposal_id: proposal_id)
        result = proposer.evaluate_proposal(proposal_id: proposal_id)
        expect(result[:success]).to be true
        expect(result[:proposal][:scores][:novelty]).to eq(0.7)
      end

      it 'parses scores from markdown-fenced JSON' do
        fenced = "```json\n#{score_json}\n```"
        allow(mock_response).to receive(:message).and_return({ content: fenced })
        result = proposer.evaluate_proposal(proposal_id: proposal_id)
        expect(result[:proposal][:scores][:novelty]).to eq(0.85)
      end

      it 'includes proposal context in the scoring prompt' do
        proposer.evaluate_proposal(proposal_id: proposal_id)
        expect(Legion::LLM).to have_received(:chat).with(hash_including(message: a_string_including('lex-eval')))
        expect(Legion::LLM).to have_received(:chat).with(hash_including(message: a_string_including('to evaluate')))
        expect(Legion::LLM).to have_received(:chat).with(hash_including(message: a_string_including('cognition')))
      end
    end
  end

  describe '.list_proposals' do
    it 'returns success: true with empty store' do
      result = proposer.list_proposals
      expect(result[:success]).to be true
      expect(result[:proposals]).to be_an(Array)
    end

    it 'returns all proposals when no status filter' do
      proposer.propose_concept(name: 'lex-a', category: :cognition, description: 'a')
      proposer.propose_concept(name: 'lex-b', category: :memory, description: 'b')
      result = proposer.list_proposals
      expect(result[:count]).to eq(2)
    end

    it 'filters by status' do
      proposer.propose_concept(name: 'lex-filter', category: :cognition, description: 'filter')
      result = proposer.list_proposals(status: :proposed)
      expect(result[:proposals]).not_to be_empty
      result[:proposals].each do |p|
        expect(p[:status]).to eq(:proposed)
      end
    end

    it 'respects limit parameter' do
      5.times { |i| proposer.propose_concept(name: "lex-lim-#{i}", category: :cognition, description: "limit #{i}") }
      result = proposer.list_proposals(limit: 3)
      expect(result[:proposals].size).to be <= 3
    end
  end

  describe '.proposal_stats' do
    it 'returns success: true' do
      expect(proposer.proposal_stats[:success]).to be true
    end

    it 'includes total count' do
      proposer.propose_concept(name: 'lex-stat', category: :cognition, description: 'stat')
      expect(proposer.proposal_stats[:stats][:total]).to eq(1)
    end
  end
end
