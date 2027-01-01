# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json'
require 'legion/logging'
require 'legion/settings'
require 'legion/extensions/mind_growth/settings'
require 'legion/extensions/mind_growth/helpers/canary'

candidate = File.expand_path(ENV.fetch('GROWTH_CANDIDATE_B') { ENV.fetch('GROWTH_CANDIDATE_A') })
canonical = File.expand_path('lib/legion/extensions/mind_growth/helpers/revision_feedback.rb')
if File.file?(canonical)
  implementation = Legion::Extensions::MindGrowth::Helpers::RevisionFeedback.instance_method(:feedback_input)
  raise 'noncanonical B' unless File.realpath(implementation.source_location.first) == File.realpath(canonical)
  raise 'B candidate differs from snapshot' unless File.binread(candidate) == File.binread(canonical)
else
  eval(File.binread(candidate), TOPLEVEL_BINDING, candidate) # rubocop:disable Security/Eval
  implementation = Legion::Extensions::MindGrowth::Helpers::RevisionFeedback.instance_method(:feedback_input)
  raise 'B candidate not observed' unless implementation.source_location.first == candidate
end

RSpec.describe 'bound feedback at the request byte boundary' do
  def emit(limit: 512, padding: 160, bound: true, measured: false)
    feedback = { source: 'independent_execution', parent: { kind: 'evaluation', id: 'e' * 64 },
                 counts: { examples: 2, failures: 1 }, failed_checks: ['f' * 64], retained_checks: ['a' * 64] }
    context = { objective: 'Preserve bound evidence.', padding: 'x' * padding }
    reader = Legion::Extensions::MindGrowth::Helpers::Canary.new
    state = { '@scope' => { comparison: measured ? 'measured_public_interface' : 'static_public_interface' },
              '@limits' => { input_bytes: limit }, '@parent' => bound ? { evaluation: 'e' * 64 } : nil,
              '@feedback' => feedback, '@external_feedback' => feedback, '@direct_grade' => 'e' * 64, '@feedback_digest' => nil }
    state.each { |name, value| reader.instance_variable_set(name, value) }
    before = Marshal.dump([context, feedback])
    raw = reader.send(:feedback_input, context: context)
    { raw: raw, payload: Legion::JSON.load(raw), reader: reader, context: context, feedback: feedback,
      unchanged: before == Marshal.dump([context, feedback]) }
  end

  it 'b01 never silently delivers ordinary context after discarding a bound feedback envelope' do
    run = emit
    expect(Legion::JSON.dump(run[:context]).bytesize).to be <= 512
    expect(run[:payload]).to include(counterexample: run[:feedback], retained_checks: run[:feedback][:retained_checks])
  end

  it 'b02 leaves an envelope-only overflow over the limit so admission holds it' do
    run = emit
    expect(run[:raw].bytesize).to be > 512
    expect(run[:reader].instance_variable_get(:@feedback_digest)).to be_nil
  end

  it 'b03 preserves fitting feedback and its successful digest handoff' do
    run = emit(limit: 4096)
    expect(run[:payload]).to include(counterexample: run[:feedback], retained_checks: run[:feedback][:retained_checks])
    expect(run[:reader].instance_variable_get(:@feedback_digest)).to eq('e' * 64)
    expect(run[:unchanged]).to be(true)
  end

  it 'b04 preserves unbound context byte-for-byte' do
    run = emit(bound: false)
    expect(run[:raw]).to eq(Legion::JSON.dump(run[:context]))
    expect(run[:reader].instance_variable_get(:@feedback_digest)).to be_nil
  end

  it 'b05 preserves the frozen both-oversized fallback and measured overflow behavior' do
    oversized = emit(padding: 1024)
    expect(oversized[:raw]).to eq(Legion::JSON.dump(oversized[:context]))
    expect(oversized[:reader].instance_variable_get(:@feedback_digest)).to be_nil
    measured = emit(measured: true)
    expect(measured[:payload][:counterexample]).to eq(measured[:feedback])
    expect(measured[:raw].bytesize).to be > 512
  end
end
