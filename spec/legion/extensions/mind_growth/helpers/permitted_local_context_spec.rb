# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/permitted_local_context'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::PermittedLocalContext do
  subject(:producer) { described_class.new }

  let(:source) do
    <<~RUBY
      def probe(sink, store, key, unused: :private_default_marker)
        first = store.fetch(key)
        second = store.lookup(key)
        sink.call(first)
        later = store.fetch(key)
      end
    RUBY
  end

  def arguments(source:, target: 'sink.call(first)', structural_symbol_keys: false)
    parsed = Prism.parse(source)
    definition = parsed.value.breadth_first_search { |node| node.is_a?(Prism::DefNode) && node.name == :probe }
    {
      source: source, path: 'approved/sample.rb', source_sha256: Digest::SHA256.hexdigest(source), method_name: 'probe',
      statement: { id: 'operator_statement', line: source.lines.index { |line| line.strip == target } + 1, text: target },
      span: { first_line: definition.location.start_line, last_line: definition.location.end_line },
      input_byte_limit: 4096, structural_symbol_keys: structural_symbol_keys
    }
  end

  def rows_with(context:, name:)
    context.fetch(:statements).select { |row| row.fetch(:write_names).include?(name) }
  end

  it 'retains all permitted statements without choosing a binding or dropping later statements' do
    context = producer.build(**arguments(source: source))
    selected = context[:statements].find { |row| row[:id] == context.dig(:selection, :statement_id) }
    expect(selected).to include(read_names: %w[first sink], write_names: [])
    expect(rows_with(context: context, name: 'first').first[:source_text]).to eq('first = store.fetch(key)')
    expect(rows_with(context: context, name: 'second').size).to eq(1)
    expect(rows_with(context: context, name: 'later').size).to eq(1)
    expect(context[:statements].flat_map(&:keys)).not_to include(:relevant, :winner, :active_binding, :expected_witness)
    expect(context.dig(:constraints, :input_byte_limit)).to eq(4096)
  end

  it 'keeps syntax facts stable when only the selected statement changes' do
    input = arguments(source: source)
    first = producer.build(**input)
    second = producer.build(**input, statement: { id: 'other', line: 3, text: 'second = store.lookup(key)' })
    expect(first.except(:selection)).to eq(second.except(:selection))
    expect(first[:selection]).not_to eq(second[:selection])
  end

  it 'retains multiline approved context without changing selector permissions' do
    text = <<~RUBY
      def probe(sink, store, key)
        first = store.fetch(
          key
        )
        sink.call(first)
      end
    RUBY
    context = producer.build(**arguments(source: text))
    expect(rows_with(context: context, name: 'first').first[:source_text]).to include("store.fetch(\n", 'key')
  end

  it 'reports both lexical candidates and shadow declarations without resolving them' do
    text = <<~RUBY
      def probe(sink, store, key)
        value = store.fetch(key)
        entries.each do |entry; value|
          value = entry.fetch(key)
          sink.call(value)
        end
      end
    RUBY
    context = producer.build(**arguments(source: text, target: 'sink.call(value)'))
    expect(rows_with(context: context, name: 'value').map { |row| row[:scope_id] }.uniq.size).to eq(2)
    block = context[:scopes].find { |row| row[:kind] == 'block' }
    expect(block[:declared_names]).to include('entry', 'value')
    expect(context[:scopes].map { |row| row[:id] }).to include(block[:parent_id])
    expect(context[:statements].filter_map { |row| row[:source_text] }.join).not_to include('entries.each')
  end

  it 'omits default values and nested method bodies while retaining permitted neutral names' do
    text = <<~RUBY
      def probe(sink, store, key, unused: private_default_reader)
        secret = "private_value_marker"
        file_literal = __FILE__
        line_literal = __LINE__
        encoding_literal = __ENCODING__
        value = store.fetch(key)
        def hidden(other)
          hidden_value = private_unrelated_reader(other)
        end
        sink.call(value)
      end
    RUBY
    context = producer.build(**arguments(source: text, target: 'sink.call(value)'))
    expect(Legion::JSON.dump(context)).not_to include('private_default_reader', 'private_value_marker', 'private_unrelated_reader', 'hidden_value')
    expect(rows_with(context: context, name: 'secret').first).to include(source_text: nil, write_names: ['secret'])
    %w[file_literal line_literal encoding_literal].each do |name|
      expect(rows_with(context: context, name: name).first[:source_text]).to be_nil
    end
    expect(rows_with(context: context, name: 'value').first[:source_text]).to eq('value = store.fetch(key)')
  end

  it 'permits only explicitly authorized structural Symbol keys' do
    text = <<~RUBY
      def probe(sink, store, key)
        indexed = store[:field]
        named = { field: store }
        secret = :private_symbol_value
        quoted = { "field" => store }
        sink.call(indexed)
      end
    RUBY
    denied = producer.build(**arguments(source: text, target: 'sink.call(indexed)'))
    allowed = producer.build(**arguments(source: text, target: 'sink.call(indexed)', structural_symbol_keys: true))
    expect(rows_with(context: denied, name: 'indexed').first[:source_text]).to be_nil
    expect(rows_with(context: allowed, name: 'indexed').first[:source_text]).to eq('indexed = store[:field]')
    expect(rows_with(context: allowed, name: 'named').first[:source_text]).to eq('named = { field: store }')
    expect(rows_with(context: allowed, name: 'secret').first[:source_text]).to be_nil
    expect(rows_with(context: allowed, name: 'quoted').first[:source_text]).to be_nil
  end

  it 'defaults omitted structural symbol permission to allow structural keys' do
    text = <<~RUBY
      def probe(sink, store, key)
        indexed = store[:field]
        named = { field: store }
        sink.call(indexed)
      end
    RUBY
    input = arguments(source: text, target: 'sink.call(indexed)').except(:structural_symbol_keys)
    context = producer.build(**input)

    expect(rows_with(context: context, name: 'indexed').first[:source_text]).to eq('indexed = store[:field]')
    expect(rows_with(context: context, name: 'named').first[:source_text]).to eq('named = { field: store }')
  end

  it 'deep-freezes an independent result without freezing or mutating caller inputs' do
    input = arguments(source: source.dup)
    input[:path] = input[:path].dup
    before = Marshal.dump(input)
    context = producer.build(**input)
    expect(Marshal.dump(input)).to eq(before)
    expect(input[:source]).not_to be_frozen
    expect(input[:path]).not_to be_frozen
    expect { context[:scopes] << {} }.to raise_error(FrozenError)
    expect { rows_with(context: context, name: 'first').first[:source_text] << 'mutation' }.to raise_error(FrozenError)
    expect { context[:scopes].first[:declared_names] << 'mutation' }.to raise_error(FrozenError)
  end

  it 'rejects inconsistent source, path, span, method, selection and limits' do
    input = arguments(source: source)
    expect(producer.build(**input, source_sha256: '0' * 64)).to be_nil
    expect(producer.build(**input, path: '../private.rb')).to be_nil
    expect(producer.build(**input, method_name: 'missing')).to be_nil
    expect(producer.build(**input, span: { first_line: 2, last_line: 6 })).to be_nil
    expect(producer.build(**input, statement: { id: 'wrong', line: 4, text: 'sink.call(other)' })).to be_nil
    expect(producer.build(**input, input_byte_limit: 0)).to be_nil
    expect(producer.build(**input, structural_symbol_keys: 'true')).to be_nil
  end

  it 'does not reinterpret a nested method as the selected method body' do
    text = <<~RUBY
      def probe(sink, store, key)
        def hidden(sink, store, key)
          secret = store.fetch(key)
          sink.call(secret)
        end
      end
    RUBY
    expect(producer.build(**arguments(source: text, target: 'sink.call(secret)'))).to be_nil
  end

  it 'is outcome-independent and carries only the actual supplied byte constraint' do
    input = arguments(source: source)
    first = producer.build(**input)
    second = producer.build(**input, outcome: 'passed', arm: 'other', recommendation: 'include_everything')
    tight = producer.build(**input, input_byte_limit: 123)
    expect(first).to eq(second)
    expect(first.except(:constraints)).to eq(tight.except(:constraints))
    expect(tight[:constraints]).to eq(input_byte_limit: 123)
  end
end
