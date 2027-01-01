# frozen_string_literal: true

require 'tmpdir'
require 'fileutils'
require 'legion/extensions/mind_growth/helpers/canary_receipts'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::CanaryReceipts do
  it 'restores the original failed fixture and rejects a different grade without advancing or writing' do
    Dir.mktmpdir do |directory|
      root = File.realpath(directory)
      source = "RSpec.describe('timer') { it { expect(2).to eq(3) } }\n"
      changed = source.sub('eq(3)', 'eq(2)')
      file = 'spec/timer_spec.rb'
      edits = [{ path: file, before: 'eq(3)', after: 'eq(2)' }]
      scope = { source: 'operator', repository: 'example/timers', base_revision: 'a' * 40, objective: 'Isolate fixtures',
                files: [{ path: file, sha256: Digest::SHA256.hexdigest(source) }] }
      case_id = Digest::SHA256.hexdigest(Legion::JSON.dump(scope.values_at(:repository, :base_revision, :objective, :files) + [{ source: 'operator' }]))
      candidate_id = Digest::SHA256.hexdigest(Legion::JSON.dump([case_id, { file => changed }]))
      candidate = { case_id: case_id, candidate_id: candidate_id, edits: edits, files: [file], status: 'proposed', activated: false, verified: false }
      FileUtils.mkdir_p(File.join(root, 'source', 'spec'))
      File.write(File.join(root, 'source', file), source)
      File.write(File.join(root, "candidate-#{case_id}.json"), Legion::JSON.dump(candidate))
      path = File.join(root, "assessment-#{candidate_id}.json")
      assessment = { case_id: case_id, candidate_id: candidate_id, method: 'static_fixture_checks', assessment_reason: 'static_fixture_checks',
                     executed: false, assessment_status: 'failed', failed_checks: ['isolated_settings'] }
      bytes = Legion::JSON.dump(assessment)
      File.write(path, bytes)
      stub_const('Legion::Extensions::Codegen::Client', Class.new)
      editor = double('pure source editor')
      allow(Legion::Extensions::Codegen::Client).to receive(:new).and_return(editor)
      allow(editor).to receive(:apply_proposal).with(sources: { file => source }, edits: edits).and_return(success: true, sources: { file => changed })
      expect(Legion::LLM).not_to receive(:structured)
      expect(Legion::Extensions::MindGrowth::Helpers::Canary).not_to receive(:new)
      growth = { enabled: true, autonomous_build: true, base_path: root, canary: scope, canary_limits: { max_revisions: 1 } }
      Legion::Settings.with_overlay(extensions: { mind_growth: growth }) do
        result = described_class.new.read
        expect(result).to include(candidate_id: candidate_id, status: :proposed, generated: false, activated: false, verified: false,
                                  assessment_status: :failed, failed_checks: [:isolated_settings], revision_status: :ready)
        expect(File.read(path)).to eq(bytes)
        File.write(path, Legion::JSON.dump(assessment.merge(candidate_id: 'd' * 64, assessment_status: 'passed', failed_checks: [])))
        expect(described_class.new.read).to include(candidate_id: candidate_id, assessment_status: :unassessed)
      end
      expect(Dir.children(root).any? { |name| name.include?('attempt') }).to be(false)
    end
  end
end
