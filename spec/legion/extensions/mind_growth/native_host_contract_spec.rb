# frozen_string_literal: true

require 'spec_helper'
require 'support/native_growth/contract'

RSpec.describe NativeGrowthIntegration::Contract do
  subject(:contract) { described_class.new(configuration: nil, pid: Process.pid, growth_root: Dir.pwd) }

  it 'refuses missing native execution instead of reporting a fixture pass' do
    expect { contract.check(record: {}, rows: []) }.to raise_error(/full native host did not become ready/)
  end

  it 'refuses an observed model request in the credential-free host scenario' do
    rows = [{ event: 'unexpected_model_call' }]
    expect { contract.check(record: {}, rows: rows) }.to raise_error(/unexpected model request/)
  end

  it 'does not count a reduced process role as the full native host' do
    rows = [{ pid: Process.pid, startup: { ready: true, role: 'lite' } }]
    expect { contract.check(record: {}, rows: rows) }.to raise_error(/full native host did not become ready/)
  end
end
