# frozen_string_literal: true

RSpec.describe Legion::Extensions::MindGrowth::Helpers::MeasuredReviewContext do
  let(:builder) { described_class.new }

  it 'reports byte-accurate edge spans and an exact prelude-plus-newline wrapper without source text' do
    context = builder.build(path: 'lib/example.rb', before: "é\nold\n", after: "é\nnew\n", prelude: "# frozen\n")

    expect(context.dig(:source_change, :before_span)).to include(byte_start: 3, byte_end: 6, line_start: 2, line_end: 2)
    expect(context.dig(:source_change, :after_span)).to include(byte_start: 3, byte_end: 6, line_start: 2, line_end: 2)
    expect(context[:evaluation_assembly]).to include(prelude_bytes: 9, joining_bytes: 1, raw_source_bytes: 7,
                                                     wrapper_sha256: Digest::SHA256.hexdigest("# frozen\n\né\nnew\n"))
    expect(context.to_s).not_to include('old', 'new')
  end

  it 'rejects unchanged or absolute targets and retains only opaque authenticated diagnostic fields' do
    expect(builder.build(path: 'lib/example.rb', before: 'é', after: 'è', prelude: '')).to be_a(Hash)
    expect(builder.build(path: '/tmp/example.rb', before: 'a', after: 'b', prelude: '')).to be_nil
    expect(builder.build(path: 'lib/example.rb', before: 'a', after: 'a', prelude: '')).to be_nil
    row = { kind: 'evaluation', id: 'a' * 64, record_sha256: 'b' * 64, target: 'lib/example.rb',
            counts: { examples: 6, passed: 6, failures: 0, pending: 0, errors: 0 }, examples: [{ id: 'c' * 64, status: 'passed' }],
            prelude_sha256: 'd' * 64, spec_sha256: 'e' * 64, suite_sha256: 'f' * 64, runner_sha256: '0' * 64, verdict: 'approve' }
    context = builder.build(path: 'lib/example.rb', before: 'a', after: 'b', prelude: '', diagnostics: [row])

    expect(context[:prior_diagnostics].first).not_to have_key(:verdict)
    expect(context[:prior_diagnostics].first).to include(counts: row[:counts], examples: row[:examples])
  end

  it 'reports raw canonical bytes and separate setup without a wrapper alias' do
    context = builder.build(path: 'lib/example.rb', before: 'before', after: 'after', prelude: 'separate setup', source_layout: 'canonical')
    expect(context[:evaluation_assembly]).to include(source_layout: 'canonical', code_sha256: Digest::SHA256.hexdigest('after'),
                                                     setup_sha256: Digest::SHA256.hexdigest('separate setup'))
    expect(context[:evaluation_assembly].keys & %i[wrapper_sha256 joining_bytes prelude_sha256]).to be_empty
  end
end
