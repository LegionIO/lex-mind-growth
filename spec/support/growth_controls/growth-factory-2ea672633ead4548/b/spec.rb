# frozen_string_literal: true

require 'digest/sha2'
require 'legion/settings'
require 'legion/extensions/factory/settings'

candidate = File.expand_path(ENV.fetch('GROWTH_CANDIDATE_B') { ENV.fetch('GROWTH_CANDIDATE_A') })
canonical = File.expand_path('lib/legion/extensions/factory/helpers/quality_gate.rb')
if File.file?(canonical)
  implementation = Legion::Extensions::Factory::Helpers::QualityGate.method(:measure)
  raise 'noncanonical B' unless File.realpath(implementation.source_location.first) == File.realpath(canonical)
  raise 'B candidate differs from snapshot' unless File.binread(candidate) == File.binread(canonical)
else
  eval(File.binread(candidate), TOPLEVEL_BINDING, candidate) # rubocop:disable Security/Eval
  implementation = Legion::Extensions::Factory::Helpers::QualityGate.method(:measure)
  raise 'B candidate not observed' unless implementation.source_location.first == candidate
end
Legion::Settings.get.load_module_settings(extensions: { factory: Legion::Extensions::Factory.default_settings })

RSpec.describe 'factory quality gate measure contract' do
  def gate(review_checks: nil, **overrides)
    review = { status: :failed, success: false, verdict: 'reject' }
    review[:checks] = review_checks if review_checks
    defaults = { tasks_completed: 2, tasks_total: 2, tasks_failed: 0, review_result: review }
    Legion::Extensions::Factory::Helpers::QualityGate.measure(**defaults.merge(overrides))
  end

  it 'b01 a failed review with unparsed failed rows must not be masked as unassessed' do
    result = gate(review_checks: { rspec: { status: :failed, success: false }, rubocop: { status: :failed, success: false } })
    expect(result[:status]).to eq(:failed)
    expect(result[:reason]).to eq(:validation_failed)
  end

  it 'b02 a failed review with error/timeout rows must not be masked as unassessed' do
    result = gate(review_checks: { rspec: { status: :failed, success: false, error: 'boom' },
                                   rubocop: { status: :failed, success: false, timeout: true } })
    expect(result[:status]).to eq(:failed)
    expect(result[:reason]).to eq(:validation_failed)
  end

  it 'b03 a parsed failed row in a failed review is correctly classified' do
    result = gate(review_checks: {
      rspec: { status: :failed, success: false, parsed: { examples: 3, failures: 1, pending: 0,
               errors_outside_of_examples: 0, passed: false } },
      rubocop: { status: :passed, success: true, parsed: { files: 2, offenses: 0, clean: true } }
    })
    expect(result[:status]).to eq(:failed)
    expect(result[:reason]).to eq(:validation_failed)
  end

  it 'b04 a fully measured passed review yields passed' do
    result = Legion::Extensions::Factory::Helpers::QualityGate.measure(
      tasks_completed: 2, tasks_total: 2, tasks_failed: 0,
      review_result: { status: :passed, success: true, verdict: 'approved',
                       checks: { rspec: { status: :passed, success: true, exit_code: 0,
                                          parsed: { examples: 3, failures: 0, pending: 0,
                                                    errors_outside_of_examples: 0, passed: true } },
                                 rubocop: { status: :passed, success: true, exit_code: 0,
                                            parsed: { files: 2, offenses: 0, clean: true } } } })
    expect(result[:status]).to eq(:passed)
    expect(result[:pass]).to eq(true)
  end

  it 'b05 a failed review with no checks stays unassessed' do
    result = gate
    expect(result[:status]).to eq(:unassessed)
    expect(result[:reason]).to eq(:missing_checks)
  end
end
