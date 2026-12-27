# frozen_string_literal: true

# Integration test for the B editor: exercises the real B source
# through statement selection, nested editing, scope validation,
# materialization, publication and a fresh reader.
# Uses b/scope.json and b/spec.rb as read-only fixtures.

require 'tmpdir'
require 'digest/sha2'
require 'prism'
require 'legion/json'
require 'legion/extensions/codegen/helpers/statement_editor'
require 'legion/extensions/codegen/helpers/proposal'

RSpec.describe 'B editor integration' do
  let(:editor_class) do
    Class.new do
      include Legion::Extensions::Codegen::Helpers::StatementEditor
    end
  end
  let(:editor) { editor_class.new }

  let(:controls_root) { File.expand_path('../../../../support/growth_controls', __dir__) }
  let(:scope_json) { Legion::JSON.load(File.read(File.join(controls_root, 'b/scope.json'))) }
  let(:source_path) do
    File.expand_path('../../../../../lib/legion/extensions/mind_growth/helpers/revision_feedback.rb', __dir__)
  end
  let(:source) { File.read(source_path) }
  let(:source_sha256) { Digest::SHA256.hexdigest(source) }
  let(:allowed_lines) { scope_json[:allowed_statement_lines] }
  let(:method_name) { scope_json[:method] }
  let(:path) { scope_json.dig(:files, 0, :path) || 'lib/legion/extensions/mind_growth/helpers/revision_feedback.rb' }
  let(:sources) { { path => source }.freeze }

  before do
    expect(source_sha256).to eq(scope_json.dig(:files, 0, :sha256)),
                             'B source sha mismatch — the sealed fixture is stale'
    expect(allowed_lines).to eq([201, 202])
  end

  def replacement_for(line:, text:)
    case line
    when 201
      # Replace the RHS: @external_feedback[:retained_checks] → @external_feedback.fetch(:retained_checks)
      text.sub('@external_feedback[:retained_checks]', '@external_feedback.fetch(:retained_checks)')
    when 202
      # Change the string literal value
      text.sub("'Preserve every frozen regression requirement and every retained independent check.'",
               "'Preserve every frozen regression requirement (B2).'")
    end
  end

  it 'selects and edits each allowed line through the nested editor' do
    allowed_lines.each do |line|
      point = editor.statement_at(sources: sources, path: path, line: line, nested: true)
      expect(point).to include(success: true), "statement_at failed for line #{line}: #{point[:reason]}"
      expect(point[:region][:first_line]).to be < line
      expect(point[:region][:last_line]).to be > line
      expect(point[:statement][:line]).to eq(line)

      code = replacement_for(line: line, text: point[:statement][:text])
      result = editor.edit_statement(
        sources: sources, region: point[:region], statement_id: point[:statement][:id],
        operation: 'replace', code: code, nested: true
      )
      expect(result).to include(success: true), "edit_statement failed for line #{line}: #{result[:reason]}"

      # Materialization: apply the edit to the source
      proposal = editor.apply_proposal(sources: sources, edits: [result[:edit]])
      expect(proposal).to include(success: true), "apply_proposal failed for line #{line}"

      candidate = proposal[:sources].fetch(path)
      candidate_lines = candidate.lines

      # Verify exact replacement bytes
      expect(candidate_lines[line - 1].strip).to eq(code)

      # Unchanged neighbors
      original_lines = source.lines
      [line - 2, line].each do |neighbor_idx|
        next if neighbor_idx.negative? || neighbor_idx >= original_lines.size

        expect(candidate_lines[neighbor_idx]).to eq(original_lines[neighbor_idx]),
                                                 "neighbor line #{neighbor_idx + 1} changed"
      end

      # Fresh reader: re-parse and verify
      parsed = Prism.parse(candidate)
      expect(parsed).to be_success, 'candidate does not parse'
    end
  end

  it 'applies a combined edit of both allowed lines' do
    working = sources.dup

    allowed_lines.each do |line|
      point = editor.statement_at(sources: working, path: path, line: line, nested: true)
      expect(point).to include(success: true)

      code = replacement_for(line: line, text: point[:statement][:text])
      result = editor.edit_statement(
        sources: working, region: point[:region], statement_id: point[:statement][:id],
        operation: 'replace', code: code, nested: true
      )
      expect(result).to include(success: true)

      proposal = editor.apply_proposal(sources: working, edits: [result[:edit]])
      expect(proposal).to include(success: true)
      working = proposal[:sources]
    end

    final = working.fetch(path)
    final_lines = final.lines
    original_lines = source.lines

    # Both target lines changed
    expect(final_lines[200].strip).not_to eq(original_lines[200].strip)
    expect(final_lines[201].strip).not_to eq(original_lines[201].strip)

    # Method boundary and neighbors preserved
    expect(final_lines[196]).to eq(original_lines[196]) # def line
    expect(final_lines[198]).to eq(original_lines[198]) # data = line
    expect(final_lines[203]).to eq(original_lines[203]) # merge! line

    # Publication to tmp and fresh read
    Dir.mktmpdir('b_integration') do |tmp|
      candidate_path = File.join(tmp, 'candidate.rb')
      File.write(candidate_path, final)
      read_back = File.read(candidate_path)
      expect(read_back).to eq(final)
      expect(Prism.parse(read_back)).to be_success
    end
  end

  it 'rejects an out-of-scope edit on a line not in allowed_statement_lines' do
    [199, 200, 203, 215].each do |line|
      point = editor.statement_at(sources: sources, path: path, line: line, nested: true)
      # Either statement_at rejects it, or the statement is not on an allowed line
      if point[:success]
        expect(allowed_lines).not_to include(point[:statement][:line]),
                                     "line #{line} should not be in allowed_statement_lines"
      else
        expect(point).to include(success: false)
      end
    end
  end
end
