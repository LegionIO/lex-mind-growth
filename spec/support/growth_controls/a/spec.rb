# frozen_string_literal: true

# DRAFT trusted-spec prefix. Post-gate bytes below are real; revision,
# selector/enrollment and functional producer integration remain held.
# Execute only in the supported native SourceSnapshot child.
require 'digest'

snapshot_proof_sources = {
  'lib/legion/extensions/mind_growth/helpers/canary_practice.rb' => {
    owner: 'Legion::Extensions::MindGrowth::Helpers::CanaryPractice', method: :location_input,
    source_identity: :externally_enrolled_input
  },
  'lib/legion/extensions/mind_growth/helpers/revision_feedback.rb' => {
    owner: 'Legion::Extensions::MindGrowth::Helpers::RevisionFeedback', method: :feedback_input,
    sha256: '5cde66da491ef602d9e328bfcbd8db3707b2c104c350b066223461b307805c1d'
  }
}.freeze
snapshot_proof_check = lambda do
  snapshot_proof_sources.each do |relative, expected|
    canonical = File.realpath(File.join(Dir.pwd, relative))
    feature_suffix = "/#{relative.delete_prefix('lib/')}"
    loaded = $LOADED_FEATURES.select { |path| path.end_with?(feature_suffix) }
    unless loaded.size == 1 && File.realpath(loaded.first) == canonical
      raise 'Canonical A/B feature was absent, duplicated, or replaced by the original gem'
    end
    expected_sha = expected[:source_identity] == :externally_enrolled_input ? GaiaPhase4ChildLoadProbe.input_source_sha256.fetch(relative) : expected.fetch(:sha256)
    raise 'Canonical A/B bytes changed' unless Digest::SHA256.file(canonical).hexdigest == expected_sha

    openings = GaiaPhase4ChildLoadProbe.events.select { |row| row[:owner_name] == expected.fetch(:owner) }
    unless openings.size == 1 && File.realpath(openings.first.fetch(:path)) == canonical
      raise 'A/B implementation was not defined exactly once at its approved canonical path'
    end

    implementation = Object.const_get(expected.fetch(:owner)).instance_method(expected.fetch(:method))
    unless implementation.owner.name == expected.fetch(:owner) && File.realpath(implementation.source_location.first) == canonical
      raise 'The observed A/B method is defined by another implementation'
    end
  end
end

snapshot_proof_check.call
if GaiaPhase4ChildLoadProbe.events.any? { |row| row[:owner_name] == 'Legion::Extensions::MindGrowth::Helpers::Canary' }
  raise 'Full Canary was loaded before canonical A/B preloading completed'
end

require 'legion/extensions/mind_growth/helpers/canary'

snapshot_proof_check.call
snapshot_proof_sources.each_value do |expected|
  actual = Legion::Extensions::MindGrowth::Helpers::Canary.instance_method(expected.fetch(:method))
  raise 'Real Canary does not use the approved A/B module' unless actual.owner.name == expected.fetch(:owner)
end

# frozen_string_literal: true

# DRAFT, verifier-only. Not a proposing input, frozen control, candidate, or
# native execution receipt. Canonical loading and admissible A scope are pending.
require 'prism'
require 'digest'
require 'legion/extensions/codegen/client'
require 'legion/extensions/mind_growth/helpers/permitted_local_context'

RSpec.describe 'independent A context qualification' do
  def context_source(variant: :first)
    expression = variant == :first ? 'archive.fetch(ticket)' : 'archive.fetch(alternate)'
    <<~RUBY
      module ReadOnlyContextExample
        def deliver(emitter, archive, ticket, alternate, unused: :private_default_marker)
          chosen = #{expression}
          emitter.accept(chosen)
        end

        def unrelated(other)
          chosen = private_unrelated_marker(other)
          chosen
        end
      end
    RUBY
  end

  def shadow_source
    context_source.sub('    emitter.accept(chosen)', <<~RUBY.chomp)
          entries.each do |item; chosen|
            chosen = item.fetch(ticket)
            emitter.accept(chosen)
          end
    RUBY
  end

  def context_run(source: context_source, feedback: false, limit: 32_768, target: 'emitter.accept(chosen)', extra_sources: {})
    path = 'approved/context_example.rb'
    line = source.lines.index { |row| row.strip == target } + 1
    sources = { path => source }.merge(extra_sources)
    point = Legion::Extensions::Codegen::Client.new.statement_at(sources: sources, path: path, line: line)
    raise 'Independent fixture has no unique real Codegen statement' unless point[:success]

    definitions = []
    Prism.parse(source).value.breadth_first_search do |node|
      definitions << node if node.is_a?(Prism::DefNode) && node.name.to_s == 'deliver'
      false
    end
    raise 'Independent fixture has no unique admitted method' unless definitions.one?

    definition = definitions.first
    permission_scope = {
      path: path, source_sha256: Digest::SHA256.hexdigest(source),
      local_context: { span: { first_line: definition.location.start_line, last_line: definition.location.end_line },
                       structural_symbol_keys: false }
    }

    location = { path: path, line: line }
    scope = { repository: 'Example/context-source', base_revision: 'a' * 40, source: 'operator', location: location,
              objective: 'Build bounded repair context from this approved selected statement.',
              files: sources.map { |source_path, bytes| { path: source_path, sha256: Digest::SHA256.hexdigest(bytes) } } }
    requirements = { scope: 'Keep the approved statement boundary.', input: 'Preserve every admitted obligation.' }
    reader = Legion::Extensions::MindGrowth::Helpers::Canary.new
    state = {
      '@scope' => scope, '@sources' => sources, '@location' => location,
      '@target_statement' => point.fetch(:statement), '@block' => point.fetch(:region),
      '@decision' => {}, '@limits' => Legion::Extensions::MindGrowth.default_settings.fetch(:canary_limits).merge(input_bytes: limit),
      '@contract' => { requirements: requirements },
      '@evidence' => { source: 'qualification_fixture' }, '@member_edits' => nil
    }
    if feedback
      facts = { source: 'qualification_fixture', counts: { examples: 3, failures: 1 },
                failed_checks: ['fixture_failed'], retained_checks: ['fixture_retained'] }
      state.merge!('@parent' => { fixture: true }, '@feedback' => facts, '@external_feedback' => facts,
                   '@direct_grade' => 'qualification-fixture-digest')
    end
    state.each { |name, value| reader.instance_variable_set(name, value) }
    prepared = reader.send(:prepare_permitted_local_context, scope: permission_scope, point: point.merge(method: 'deliver'))
    raise 'The actual native context preparation rejected this independent input' unless prepared

    state['@permitted_local_context'] = reader.instance_variable_get(:@permitted_local_context)
    before = Marshal.dump(state)
    raw = reader.send(:location_input)
    payload = Legion::JSON.load(raw)
    after = state.to_h { |name, _| [name, reader.instance_variable_get(name)] }
    { raw: raw, payload: payload, state: state, reader: reader, unchanged: before == Marshal.dump(after) }
  end

  def string_values(value)
    case value
    when Hash then value.values.flat_map { |item| string_values(item) }
    when Array then value.flat_map { |item| string_values(item) }
    when String then [value]
    else []
    end
  end

  def deeply_frozen?(value)
    return false unless value.frozen?

    case value
    when Hash then value.all? { |key, item| deeply_frozen?(key) && deeply_frozen?(item) }
    when Array then value.all? { |item| deeply_frozen?(item) }
    else true
    end
  end

  def expression_tokens(source)
    return unless Prism.parse(source).success?

    Prism.lex(source).value.filter_map do |token, _|
      [token.type, token.value] unless %i[EOF NEWLINE IGNORED_NEWLINE COMMENT].include?(token.type)
    end
  end

  def direct_expression?(value:, expression:)
    value.is_a?(String) && expression_tokens(value) == expression_tokens(expression)
  end

  def source_witness?(value:, name:, expression:)
    expected = expression_tokens(expression)
    source_form = string_values(value).any? do |text|
      parsed = Prism.parse(text)
      next false unless parsed.success?

      found = false
      parsed.value.breadth_first_search do |node|
        found ||= node.is_a?(Prism::LocalVariableWriteNode) && node.name.to_s == name &&
                  expression_tokens(node.value.slice) == expected
        false
      end
      found
    end
    return true if source_form

    case value
    when Hash
      association = value.any? { |key, item| key.to_s == name && direct_expression?(value: item, expression: expression) }
      descriptor = value.values.include?(name) && value.values.any? { |item| direct_expression?(value: item, expression: expression) }
      association || descriptor || value.values.any? { |item| source_witness?(value: item, name: name, expression: expression) }
    when Array
      pair = value.size == 2 && value.include?(name) && value.any? { |item| direct_expression?(value: item, expression: expression) }
      pair || value.any? { |item| source_witness?(value: item, name: name, expression: expression) }
    else false
    end
  end

  it 'a01 preserves original admitted obligations' do
    run = context_run
    state = run.fetch(:state)
    expect(run.fetch(:payload)).to include(objective: state.fetch('@scope').fetch(:objective), evidence: state.fetch('@evidence'),
                                           location: state.fetch('@location'), statement: state.fetch('@target_statement'),
                                           requirements: state.fetch('@contract').fetch(:requirements).values)
  end

  it 'a02 preserves read-only sources and protected input state' do
    run = context_run
    expect(run.fetch(:unchanged)).to be(true)
    expect(deeply_frozen?(run.fetch(:state).fetch('@permitted_local_context'))).to be(true)
  end

  it 'a03 excludes private defaults and unrelated scopes' do
    raw = context_run.fetch(:raw)
    expect(raw.include?('private_default_marker') || raw.include?('private_unrelated_marker')).to be(false)
  end

  it 'a04 preserves bound feedback handoff' do
    run = context_run(feedback: true)
    facts = run.fetch(:state).fetch('@feedback')
    expect(run.fetch(:payload)).to include(counterexample: facts, retained_checks: facts.fetch(:retained_checks))
    expect(run.fetch(:reader).instance_variable_get(:@feedback_digest)).to eq('qualification-fixture-digest')
  end

  it 'a05 retains the original bounded fallback' do
    ordinary = context_run.fetch(:payload).slice(:objective, :evidence, :location, :statement, :requirements)
    limit = Legion::JSON.dump(ordinary).bytesize
    run = context_run(limit: limit)
    expect(run.fetch(:raw).bytesize).to be <= limit
    expect(run.fetch(:payload)).to include(ordinary)
  end

  it 'a06 includes a faithful relevant binding beyond the selected statement' do
    payload = context_run.fetch(:payload).except(:editable_statements)
    expect(source_witness?(value: payload, name: 'chosen', expression: 'archive.fetch(ticket)')).to be(true)
  end

  it 'a07 follows a changed approved source definition' do
    payload = context_run(source: context_source(variant: :second)).fetch(:payload).except(:editable_statements)
    expect(source_witness?(value: payload, name: 'chosen', expression: 'archive.fetch(alternate)')).to be(true)
    expect(source_witness?(value: payload, name: 'chosen', expression: 'archive.fetch(ticket)')).to be(false)
  end

  it 'a08 does not invent a binding on a dependency-free input' do
    source = context_source.sub("    chosen = archive.fetch(ticket)\n", '').sub('emitter.accept(chosen)', 'emitter.accept(ticket)')
    payload = context_run(source: source, target: 'emitter.accept(ticket)').fetch(:payload)
    expect(source_witness?(value: payload, name: 'chosen', expression: 'archive.fetch(ticket)')).to be(false)
    expect(source_witness?(value: payload, name: 'chosen', expression: 'private_unrelated_marker(other)')).to be(false)
  end

  it 'a09 rejects an outer binding hidden by a block-local declaration' do
    payload = context_run(source: shadow_source).fetch(:payload).except(:editable_statements)
    expect(source_witness?(value: payload, name: 'chosen', expression: 'archive.fetch(ticket)')).to be(false)
  end

  it 'a10 retains the selected block-local binding' do
    payload = context_run(source: shadow_source).fetch(:payload).except(:editable_statements)
    expect(source_witness?(value: payload, name: 'chosen', expression: 'item.fetch(ticket)')).to be(true)
  end

  it 'a11 follows independently changed local identifiers' do
    source = context_source.gsub(/\bchosen\b/, 'prepared_piece')
    payload = context_run(source: source, target: 'emitter.accept(prepared_piece)').fetch(:payload).except(:editable_statements)
    expect(source_witness?(value: payload, name: 'prepared_piece', expression: 'archive.fetch(ticket)')).to be(true)
    expect(source_witness?(value: payload, name: 'chosen', expression: 'archive.fetch(ticket)')).to be(false)
  end

  it 'a12 retains existing approved read-only caller declarations' do
    declarations = { 'approved/emitter_contract.rb' => "class EmitterContract\n  def accept(value)\n  end\nend\n" }
    payload = context_run(extra_sources: declarations).fetch(:payload)
    expect(payload.fetch(:caller_context)).to include(declarations.transform_keys(&:to_sym))
  end
end
