# frozen_string_literal: true

RSpec.describe NativeGrowthFixture do
  it 'normalizes case' do
    expect(described_class.normalize(value: 'HELLO')).to eq('hello')
  end

  it 'removes surrounding whitespace' do
    expect(described_class.normalize(value: ' Hello ')).to eq('hello')
  end

  it 'retains punctuation' do
    expect(described_class.normalize(value: 'HELLO!')).to eq('hello!')
  end
end
