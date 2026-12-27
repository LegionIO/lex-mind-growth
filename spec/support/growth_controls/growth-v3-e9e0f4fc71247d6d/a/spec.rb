# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json'
require 'legion/logging'
require 'legion/settings'
require 'legion/extensions/mind_growth/settings'
require 'legion/extensions/mind_growth/helpers/canary'

candidate = File.expand_path(ENV.fetch('GROWTH_CANDIDATE_A'))
canonical = File.expand_path('lib/legion/extensions/mind_growth/helpers/verification_request_input.rb')
if File.file?(canonical)
  implementation = Legion::Extensions::MindGrowth::Helpers::VerificationRequestInput.instance_method(:prepare_verification_input)
  raise 'noncanonical A' unless File.realpath(implementation.source_location.first) == File.realpath(canonical)
  raise 'A candidate differs from snapshot' unless File.binread(candidate) == File.binread(canonical)
else
  eval(File.binread(candidate), TOPLEVEL_BINDING, candidate) # rubocop:disable Security/Eval
  implementation = Legion::Extensions::MindGrowth::Helpers::VerificationRequestInput.instance_method(:prepare_verification_input)
  raise 'A candidate not observed' unless implementation.source_location.first == candidate
end
Legion::Settings.get.load_module_settings(extensions: { mind_growth: Legion::Extensions::MindGrowth.default_settings })

RSpec.describe 'public obligation evidence selection' do
  def prepare(labels: { ('a' * 64).to_sym => 'Keep bound feedback intact when ordinary context fits.',
                        ('b' * 64).to_sym => 'Unbound ordinary context is unchanged.',
                        ('c' * 64).to_sym => 'Not executed; must not be presented as measured.' })
    source = "module Example\n  def deliver(value)\n    value\n  end\nend\n"
    point = { statement: { id: 'statement_1', line: 3, text: 'value' }, method: 'deliver', region: {} }
    proof = { kind: 'evaluation', id: 'd' * 64, counts: { examples: 3, failures: 1, pending: 1 },
              scope: { objective: 'Preserve the admitted obligations.', public_obligations: labels },
              execution: { stages: { specs: { evidence: { examples: [
                { id: 'a' * 64, status: 'failed' }, { id: 'b' * 64, status: 'passed' },
                { id: 'c' * 64, status: 'pending' }
              ] } } } } }
    proof[:scope].delete(:public_obligations) if labels.nil?
    reader = Legion::Extensions::MindGrowth::Helpers::Canary.new
    original = Marshal.dump(proof)
    reader.send(:prepare_verification_input, proof: proof, scope: { path: 'example.rb', task: proof[:scope][:objective] },
                sources: { 'example.rb' => source }, points: [point])
    { feedback: reader.instance_variable_get(:@external_feedback), proof: proof, original: original }
  end

  it 'a01 exposes the permitted failed obligation label, not just its opaque id' do
    run = prepare
    expect(run[:feedback].dig(:obligations, ('a' * 64).to_sym)).to eq(run[:proof][:scope][:public_obligations][('a' * 64).to_sym])
  end

  it 'a02 exposes the permitted retained obligation label' do
    run = prepare
    expect(run[:feedback].dig(:obligations, ('b' * 64).to_sym)).to eq(run[:proof][:scope][:public_obligations][('b' * 64).to_sym])
  end

  it 'a03 preserves failed and retained identities and native counts' do
    run = prepare
    expect(run[:feedback]).to include(failed_checks: ['a' * 64], retained_checks: ['b' * 64],
                                     source: 'independent_execution', parent: { kind: 'evaluation', id: 'd' * 64 },
                                     counts: run[:proof][:counts])
  end

  it 'a04 excludes unexecuted labels and leaves proof input read-only' do
    run = prepare
    expect(run[:feedback].fetch(:obligations, {})).not_to have_key(('c' * 64).to_sym)
    expect(Marshal.dump(run[:proof])).to eq(run[:original])
  end

  it 'a05 never invents obligation meaning when the public grant is absent' do
    run = prepare(labels: nil)
    expect(run[:feedback].fetch(:obligations, {})).to eq({})
    expect(run[:feedback][:retained_checks]).to eq(['b' * 64])
  end
end
