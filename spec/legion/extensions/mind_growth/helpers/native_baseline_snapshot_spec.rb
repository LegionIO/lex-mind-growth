# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/native_baseline_snapshot'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::NativeBaselineSnapshot do
  let(:target) { 'lib/example/target.rb' }
  let(:source) { "module Example; end\n" }
  let(:request) { { mode: 'baseline', path: target, source_sha256: Digest::SHA256.hexdigest(source) } }

  it 'returns only pinned canonical raw-source enrollment facts' do
    context = "module Context; end\n"
    setup = "require 'example/context'\n"
    result = described_class.new.build(request: request, target: target, target_bytes: source, target_sha256: Digest::SHA256.hexdigest(source),
                                       readonly_sources: { 'lib/example/context.rb' => { source: context, sha256: Digest::SHA256.hexdigest(context) } },
                                       setup: { source: setup, sha256: Digest::SHA256.hexdigest(setup) })

    expect(result.keys).to contain_exactly(:target_path, :readonly_sources, :setup, :raw_target_sha256, :raw_target_bytes)
    expect(result).to include(target_path: target, raw_target_sha256: Digest::SHA256.hexdigest(source), raw_target_bytes: source.bytesize)
    expect(result.fetch(:readonly_sources)).to eq('lib/example/context.rb' => { source: context, sha256: Digest::SHA256.hexdigest(context) })
    expect(result.fetch(:setup)).to eq(source: setup, sha256: Digest::SHA256.hexdigest(setup))
    expect(result.fetch(:readonly_sources).fetch('lib/example/context.rb').fetch(:source)).to be_frozen
    expect(result.fetch(:setup).fetch(:source)).to be_frozen
  end

  it 'rejects flat-wrapper identity and noncanonical or altered inputs' do
    snapshot = described_class.new
    valid = { 'lib/example/context.rb' => { source: 'context', sha256: Digest::SHA256.hexdigest('context') } }
    setup = { source: 'setup', sha256: Digest::SHA256.hexdigest('setup') }
    expect(snapshot.build(request: request, target: target, target_bytes: "# frozen\n#{source}", target_sha256: Digest::SHA256.hexdigest(source),
                          readonly_sources: valid, setup: setup)).to be_nil
    expect(snapshot.build(request: request, target: target, target_bytes: source, target_sha256: Digest::SHA256.hexdigest(source),
                          readonly_sources: { 'lib/../escape.rb' => valid.values.first }, setup: setup)).to be_nil
  end

  it 'keeps the original request separate from an explicitly authenticated target identity' do
    origin = request.merge(source_sha256: '0' * 64)
    original = Marshal.dump(origin)
    result = described_class.new.build(request: origin, target: target, target_bytes: source, target_sha256: Digest::SHA256.hexdigest(source),
                                       readonly_sources: {}, setup: { source: '', sha256: Digest::SHA256.hexdigest('') })
    expect(result[:raw_target_sha256]).to eq(Digest::SHA256.hexdigest(source))
    expect(Marshal.dump(origin)).to eq(original)
  end
end
