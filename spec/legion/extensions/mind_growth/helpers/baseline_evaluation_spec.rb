# frozen_string_literal: true

require 'tmpdir'
require 'legion/extensions/eval'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::CandidateVerification do
  around do |example|
    Dir.mktmpdir('baseline-evaluation', Etc.systmpdir) do |directory|
      @root = File.realpath(directory)
      Dir.mkdir(File.join(@root, 'source'))
      @source = "module BaselineExample\n  def self.value = false\nend\n"
      File.write(File.join(@root, 'source', 'source.rb'), @source)
      scope = { source: 'operator', asset: { kind: 'qualification_fixture', id: 'unit', sha256: Digest::SHA256.hexdigest(@source) },
                objective: 'Satisfy the independent frozen behavior.', files: [{ path: 'source.rb', sha256: Digest::SHA256.hexdigest(@source) }] }
      files = { scope: Legion::JSON.dump(scope), prelude: "# frozen_string_literal: true\n",
                spec: "RSpec.describe('baseline') { it('meets the requirement') { expect(BaselineExample.value).to be(true) } }\n" }
      @request = { mode: 'baseline', trial_id: 'unit-baseline', run_id: 'first', source_root: File.join(@root, 'source'), path: 'source.rb' }
      files.each do |name, bytes|
        path = File.join(@root, "#{name}.txt")
        File.write(path, bytes)
        @request[:"#{name}_path"] = path
        @request[:"#{name}_sha256"] = Digest::SHA256.hexdigest(bytes)
      end
      native_id = './spec/generated_spec.rb[1:1]'
      mapping = { spec_sha256: @request[:spec_sha256], prelude_sha256: @request[:prelude_sha256], source_sha256: Digest::SHA256.hexdigest(@source),
                  verifier_sha256: @request[:spec_sha256], case_manifest_sha256: @request[:scope_sha256],
                  required_pending: 0, required_suite_errors: 0, required_example_count: 1,
                  required_checks: [{ check_id: 'unit.a', native_rspec_id: native_id,
                                      opaque_example_id: Digest::SHA256.hexdigest(Legion::JSON.dump([@request[:spec_sha256], native_id])) }] }
      bytes = Legion::JSON.dump(mapping)
      @request[:suite_path] = File.join(@root, 'mapping.json')
      @request[:suite_sha256] = Digest::SHA256.hexdigest(bytes)
      File.write(@request[:suite_path], bytes)
      growth = { enabled: true, autonomous_build: true, base_path: @root, local_verification: { enabled: true, request: @request } }
      Legion::Settings.with_overlay(extensions: { mind_growth: growth }, codegen: { self_generate: { validation: { run_specs: true, llm_review: true } } }) do
        example.run
      end
    end
  end

  it 'records actual deterministic execution without a proposal, model call or approval' do
    expect(Legion::LLM).not_to receive(:structured)
    result = described_class.new.verify(request: @request, canary: nil)
    expect(result).to include(success: true, status: :baseline_recorded, assessment_status: :failed, qualified: false, approved: false)
    record = Legion::JSON.load(File.read(File.join(@root, result[:artifact])))
    expect(record[:classification]).to eq('independent_baseline')
    expect(record).not_to have_key(:candidate_id)
    expect(record).not_to have_key(:candidate_sources)
    expect(record[:evaluation]).not_to have_key(:verdict)
    expect(record[:evaluation]).not_to have_key(:approval)
    stage = record.dig(:evaluation, :stages, :specs)
    expect(stage).to include(passed: false, exit_code: 1)
    expect(stage[:evidence]).to include(pid: a_value > 0, code_sha256: Digest::SHA256.hexdigest("#{File.read(@request[:prelude_path])}\n#{@source}"))
    proof = described_class.new.execution_evidence(kind: 'evaluation', id: result[:evaluation_id])
    expect(proof).to include(kind: 'evaluation', id: result[:evaluation_id], counts: include(examples: 1, failures: 1))
    expect(described_class.new.verify(request: @request, canary: nil)).to eq(result.merge(replayed: true))
  end
end
