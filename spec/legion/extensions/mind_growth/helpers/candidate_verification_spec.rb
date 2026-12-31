# frozen_string_literal: true

require 'tmpdir'
require 'fileutils'
require 'legion/extensions/codegen/helpers/proposal'
require 'legion/extensions/eval/helpers/spec_runner'
require 'legion/extensions/mind_growth/helpers/candidate_verification'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::CandidateVerification do
  let(:evaluator) { double('independent Eval client') }
  let(:path) { 'lib/repair.rb' }
  let(:source) { "module Repair\n  def self.call = :old\nend\n" }
  let(:candidate) { source.sub(':old', ':new') }
  let(:baseline_review) do
    { passed: false, verdict: 'revise', stages: { specs: { passed: false, exit_code: 1, output: '3 examples, 1 failure', errors: 'specs failed' } } }
  end
  let(:candidate_review) do
    { passed: true, verdict: 'approve', stages: { specs: { passed: true, exit_code: 0, output: '3 examples, 0 failures', errors: '' } } }
  end

  around do |example|
    Dir.mktmpdir('candidate-verification', Etc.systmpdir) do |directory|
      @root = File.realpath(directory)
      FileUtils.mkdir_p(File.join(@root, 'source', 'lib'))
      File.write(File.join(@root, 'source', path), source)
      scope = { source: 'operator', repository: 'example/repair', base_revision: 'a' * 40, objective: 'Repair the selected operation.',
                files: [{ path: path, sha256: Digest::SHA256.hexdigest(source) }] }
      files = { scope: Legion::JSON.dump(scope), proposal: Legion::JSON.dump({ edits: [{ path: path, before: ':old', after: ':new' }] }),
                spec: "RSpec.describe('repair') { it('works') { expect(Repair.call).to eq(:new) } }\n", prelude: "# frozen_string_literal: true\n" }
      @request = { mode: 'operator_control', trial_id: 'local-trial', run_id: 'first-run', source_root: File.join(@root, 'source'), path: path }
      files.each do |name, content|
        location = File.join(@root, "#{name}.txt")
        File.write(location, content)
        @request[:"#{name}_path"] = location
        @request[:"#{name}_sha256"] = Digest::SHA256.hexdigest(content)
      end
      growth = { enabled: true, autonomous_build: true, base_path: @root, canary: nil,
                 local_verification: { enabled: true, request: @request } }
      Legion::Settings.with_overlay(extensions: { mind_growth: growth }, codegen: { self_generate: { validation: { run_specs: true } } }) { example.run }
    end
  end

  before do
    stub_const('Legion::Extensions::Codegen::Client', Class.new { include Legion::Extensions::Codegen::Helpers::Proposal })
    stub_const('Legion::Extensions::Eval::Client', Class.new)
    allow(Legion::Extensions::Eval).to receive(:settings).and_return(review: { minimum_confidence: 0.5 })
    allow(Legion::Extensions::Eval::Client).to receive(:new)
      .with(spec_runner: instance_of(Legion::Extensions::Eval::Helpers::SpecRunner), measured_review_context: true).and_return(evaluator)
    allow(evaluator).to receive(:review_generated).and_return(baseline_review, candidate_review)
  end

  def verify
    described_class.new.verify(request: @request, canary: { success: false, reason: :not_started })
  end

  def record_for(result)
    Legion::JSON.load(File.read(File.join(@root, result.fetch(:artifact))))
  end

  it 'requires the approved spec execution policy before review' do
    Legion::Settings.with_overlay(codegen: { self_generate: { validation: { run_specs: false } } }) do
      expect(verify).to include(success: false, reason: :spec_execution_required)
    end
    expect(evaluator).not_to have_received(:review_generated)
  end

  it 'releases the durable claim before review and holds an interrupted original review without repeating it' do
    allow(evaluator).to receive(:review_generated) do
      claim = Dir.glob(File.join(@root, 'verification-*.lock')).fetch(0)
      File.open(claim, File::RDONLY | File::NOFOLLOW) do |file|
        expect(file.flock(File::LOCK_EX | File::LOCK_NB)).to be_truthy
      end
      expect(verify).to include(success: false, reason: :verification_return_unavailable)
      raise SystemExit, 1
    end

    expect { verify }.to raise_error(SystemExit)
    expect(verify).to include(success: false, reason: :verification_return_unavailable)
    expect(evaluator).to have_received(:review_generated).once
  end

  it 'uses identical frozen specs on exact original and Codegen-materialized bytes' do
    result = verify
    expect(result).to include(success: true, qualified: true, approved: true)
    expect(evaluator).to have_received(:review_generated).with(code: "# frozen_string_literal: true\n\n#{source}",
                                                               spec_code: File.read(@request[:spec_path]), context: include(arm: :baseline))
    expect(evaluator).to have_received(:review_generated).with(code: "# frozen_string_literal: true\n\n#{candidate}",
                                                               spec_code: File.read(@request[:spec_path]), context: include(arm: :candidate))
    record = record_for(result)
    expect(record).to include(classification: 'assisted_mechanics_only', qualified: true, approved: true)
    expect(record[:candidate_sources].fetch(path.to_sym)).to eq(candidate)
    expect(File.read(File.join(@root, 'source', path))).to eq(source)
    expect(record[:binding][:admission]).to be_nil
  end

  it 'replays JSON-symbolized source paths without another review or evaluator call' do
    first = verify
    expect(verify).to eq(first)
    expect(described_class.new.verified(verification_id: first[:verification_id])[:verification_id]).to eq(first[:verification_id])
    expect(evaluator).to have_received(:review_generated).exactly(2).times
  end

  it 'recovers interrupted receipt publication without repeating independent review' do
    first = verify
    File.unlink(File.join(@root, "verification-record-#{first[:verification_id]}.json"))
    expect(verify).to eq(first)
    expect(described_class.new.verified(verification_id: first[:verification_id])).not_to be_nil
    expect(evaluator).to have_received(:review_generated).exactly(2).times
  end

  it 'keeps a passing deterministic grade separate from an independent policy rejection' do
    candidate_review.merge!(passed: false, verdict: 'reject')
    result = verify
    expect(result).to include(success: false, qualified: true, approved: false)
    expect(record_for(result).dig(:qualification, :passed)).to be(true)
    expect(described_class.new.verified(verification_id: result[:verification_id])).to be_nil
  end

  it 'rejects a timeout as baseline qualification evidence' do
    baseline_review[:stages][:specs].merge!(exit_code: -1, output: 'specs timed out')
    expect(verify).to include(success: false, qualified: false)
  end

  it 'keeps an unsupported native review unassessed without approval or automatic retry' do
    baseline_review[:stages] = { llm_review: { passed: false, status: :unsupported, reason: 'native_review_controls_unsupported' } }
    expect(verify).to include(success: false, status: :held, reason: :independent_review_unavailable,
                              assessment_status: :unassessed, qualified: false, approved: false)
    expect(verify).to include(status: :held, reason: :verification_return_unavailable)
    expect(evaluator).to have_received(:review_generated).once
    expect(Dir.glob(File.join(@root, 'verification-*.json'))).to be_empty
  end

  it 'rejects a candidate that loses frozen examples despite a passing verdict' do
    candidate_review[:stages][:specs][:output] = '1 example, 0 failures'
    expect(verify).to include(success: false, qualified: false, approved: true)
  end

  it 'rejects source drift before invoking independent execution' do
    File.write(File.join(@root, 'source', path), candidate)
    expect(verify).to include(reason: :invalid_verification_source)
    expect(evaluator).not_to have_received(:review_generated)
  end

  it 'rejects a request differing from startup admission before execution' do
    expect(described_class.new.verify(request: @request.merge(run_id: 'unapproved'), canary: {})).to include(reason: :unapproved_verification_request)
    expect(evaluator).not_to have_received(:review_generated)
  end

  it 'refuses fixture changes after baseline and writes no verification receipt' do
    allow(evaluator).to receive(:review_generated) do
      File.write(@request[:spec_path], 'changed')
      baseline_review
    end
    expect(verify).to include(reason: :stale_verification)
    expect(evaluator).to have_received(:review_generated).once
    expect(Dir.glob(File.join(@root, 'verification-*.json'))).to be_empty
  end

  it 'rejects edited receipts and unapproved verification identities on cold read' do
    result = verify
    expect(described_class.new.verified(verification_id: 'b' * 64)).to be_nil
    record = record_for(result).merge(approved: false)
    location = File.join(@root, "verification-record-#{result[:verification_id]}.json")
    File.chmod(0o600, location)
    File.write(location, Legion::JSON.dump(record))
    expect(described_class.new.verified(verification_id: result[:verification_id])).to be_nil
  end

  it 'consumes exact approved bytes under a new probe scope with verification disabled and no editor or evaluator' do
    result = verify
    hide_const('Legion::Extensions::Codegen::Client')
    hide_const('Legion::Extensions::Eval::Client')
    Legion::Settings.with_overlay(extensions: { mind_growth: { canary:             { objective: 'A separate actual runner probe.' },
                                                               local_verification: { enabled: false, request: nil } } }) do
      record = described_class.new.verified(verification_id: result[:verification_id])
      expect(record[:candidate_sources].fetch(path.to_sym)).to eq(candidate)
    end
    expect(evaluator).to have_received(:review_generated).exactly(2).times
  end

  it 'does not reinterpret a generated receipt as an operator control to bypass admission' do
    proposal = Legion::JSON.load(File.read(@request[:proposal_path])).merge(candidate_id: 'b' * 64)
    bytes = Legion::JSON.dump(proposal)
    File.write(@request[:proposal_path], bytes)
    @request[:proposal_sha256] = Digest::SHA256.hexdigest(bytes)
    expect(verify).to include(reason: :invalid_verification_proposal)
    expect(evaluator).not_to have_received(:review_generated)
  end
end
