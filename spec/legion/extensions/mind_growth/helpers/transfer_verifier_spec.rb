# frozen_string_literal: true

require 'tmpdir'
require 'legion/extensions/mind_growth/helpers/transfer_verifier'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::TransferVerifier do
  it 'loads the three public case pin sets without sealed data' do
    %w[c07 c19 c31].each do |case_id|
      inputs = described_class.for_case(case_id: case_id)
      expect(inputs).to include(case_id: case_id, module_name: case_id.upcase, required_vectors: be > 0)
      expect(inputs.fetch(:sealed_data_file)).to include(path: nil)
    end
  end

  it 'rejects an unknown case before any execution' do
    expect { described_class.for_case(case_id: 'q02') }.to raise_error(ArgumentError, 'unknown transfer case')
  end

  it 'fails closed when the staged private data is absent or has no pinned digest' do
    executor = Class.new do
      def call(**)
        raise 'executor must not run'
      end
    end.new
    verifier = described_class.new(executor: executor)
    result = verifier.verify(case_id: 'c07', source: 'module C07; end', source_sha256: Digest::SHA256.hexdigest('module C07; end'),
                             sealed_data_path: '/missing/transfer-data.json', sealed_data_sha256: '0' * 64)
    expect(result).to include(status: 'unassessed', reason: :sealed_data_unavailable)
  end

  it 'loads staged sealed JSON through the default control root and verifier executor' do
    source = <<~RUBY
      module C07
        def self.call(rows:, tag:, **)
          row = rows.find { |item| item[:p] == tag }
          row ? row[:q] : 'vacant'
        end
      end
    RUBY
    checks = [
      { id: 'c07.a', vectors: [{ input: { rows: [{ p: 'nil-key', q: nil }], tag: 'nil-key' }, expected: nil },
                               { input: { rows: [{ p: 'false-key', q: false }], tag: 'false-key' }, expected: false }] },
      { id: 'c07.b', vectors: [{ input: { rows: [{ p: 'repeat', q: 14 }, { p: 'repeat', q: 19 }], tag: 'repeat' }, expected: 14 },
                               { input: { rows: [{ p: 'other', q: 'value' }], tag: 'missing' }, expected: 'vacant' }] },
      { id: 'c07.c', vectors: [{ input: { rows: [], tag: 'empty' }, expected: 'vacant' },
                               { input: { rows: [{ p: 'occupied', q: 'value' }], tag: 'empty' }, expected: 'vacant' },
                               { input: { rows: [{ p: 'blank', q: '' }], tag: 'blank' }, expected: '' }] }
    ]

    Dir.mktmpdir('transfer-verifier-sealed') do |directory|
      path = File.join(directory, 'c07.json')
      bytes = Legion::JSON.dump(checks: checks)
      File.binwrite(path, bytes)
      digest = Digest::SHA256.hexdigest(bytes)
      result = described_class.new.verify(case_id: 'c07', source: source, source_sha256: Digest::SHA256.hexdigest(source),
                                          sealed_data_path: path, sealed_data_sha256: digest)

      isolation_available = Legion::Extensions::Exec::Helpers::IsolatedRuby.sandbox_available?
      expect(isolation_available).to be(true) if RUBY_PLATFORM.include?('darwin')
      unless isolation_available
        expect(result).to include(case_id: 'c07', status: 'unassessed', reason: :isolation_unavailable)
        expect(result).not_to have_key(:execution)
        next
      end

      expect(result).to include(case_id: 'c07', status: 'assessed', executed_vectors: 7,
                                required_vectors: 7, passed: true)
      expect(result.fetch(:checks)).to eq([{ id: 'c07.a', passed: true }, { id: 'c07.b', passed: true },
                                           { id: 'c07.c', passed: true }])
      execution = result[:execution]
      expect(execution).to include(boundary: :seatbelt, protected_paths: be_an(Array))
      expect(execution.fetch(:pid)).to be_a(Integer).and(be > 0)
      expect(execution.fetch(:profile_sha256)).to match(/\A[0-9a-f]{64}\z/)
    end
  end
end
