# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/assessment_input'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::AssessmentInput do
  def decode(bytes:, max_bytes: 65_536, max_depth: 12, **)
    described_class.decode(bytes: bytes, max_bytes: max_bytes, max_depth: max_depth)
  end

  it 'rejects equivalent escaped duplicate members before native decoding discards one' do
    bytes = '{"value":1,"\\u0076alue":2}'
    expect { decode(bytes: bytes) }.to raise_error(described_class::Rejected, /duplicate/i)
  end

  it 'counts structural depth without treating quoted punctuation as containers or keys' do
    bytes = '{"text":"quoted \\"key\\": [{ not structure }]","object":{"key":1}}'
    expect(decode(bytes: bytes, max_depth: 2)).to eq(text: 'quoted "key": [{ not structure }]', object: { key: 1 })
    expect { decode(bytes: "#{'[' * 13}0#{']' * 13}") }.to raise_error(described_class::Rejected, /depth/i)
  end

  it 'keeps member uniqueness local to its actual object' do
    expect(decode(bytes: '{"left":{"id":1},"right":{"id":2}}')).to eq(left: { id: 1 }, right: { id: 2 })
  end

  it 'checks bytes before decoding and leaves malformed JSON to the native decoder' do
    allow(Legion::JSON).to receive(:load).and_call_original
    expect(Legion::JSON).not_to receive(:load).with(' ' * 65_537)
    expect { decode(bytes: ' ' * 65_537) }.to raise_error(described_class::Rejected, /byte/i)
    expect { decode(bytes: '{"value":invalid}') }.to raise_error(Legion::JSON::ParseError)
  end
end
