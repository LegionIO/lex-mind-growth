# frozen_string_literal: true

require 'tmpdir'
require_relative '../../../support/verified_build/fixture'

RSpec.describe 'Ordinary verified build integration' do
  around do |example|
    Dir.mktmpdir('verified-build-integration-', Etc.systmpdir) do |directory|
      @directory = File.realpath(directory)
      example.run
    end
  end

  def build(scenario)
    VerifiedBuildSupport::Fixture.new(directory: @directory).run(scenario: scenario)
  end

  def failure_details(report)
    preparation = report[:preparation]
    { errors:      report[:result][:pipeline][:errors],
      preparation: preparation.is_a?(Hash) && preparation.slice(:success, :created_lock, :gemfile_sha256, :lock_sha256) }.inspect
  end

  it 'uses a real Codegen scaffold, owner input, independent Eval and frozen Exec to produce a usable registered product' do
    report = build('fresh_lock')
    expect(report[:evidence_kind]).to eq('RSpec_test_transport_only_not_native_daemon_or_RSI')
    expect(report[:scaffold]).to include(success: true)
    expect(report[:scaffold][:files_created]).to be_positive
    expect(report[:scaffold_files].keys.grep(%r{\Alib/.*/(?:helpers|runners)/[^/]+\.rb\z}).size).to eq(2)
    expect(report[:owner_approval]).to include(success: true)
    expect(report[:result]).to include(success: true, proposal: include(status: 'passing')), failure_details(report)
    pipeline = report[:result][:pipeline]
    expect(pipeline[:stage]).to eq('complete')
    expect(pipeline[:artifacts].keys).to eq(%i[scaffold implement test validate register])
    implementation = pipeline[:artifacts][:implement]
    expect(implementation).to include(source: 'operator_supplied', files_implemented: 2)
    expect(implementation[:review]).to include(success: true, verdict: 'approve')
    expect(implementation.dig(:review, :verification)).to include(success: true)
    measured = implementation.dig(:review, :verification, :rspec, :parsed)
    expect(measured).to include(failures: 0, pending: 0, errors_outside_of_examples: 0, passed: true)
    expect(measured[:examples]).to be_positive
    expect(implementation.dig(:review, :verification, :rubocop, :parsed)).to include(offenses: 0, clean: true)
    expect(pipeline[:artifacts][:test]).to include(success: true)
    expect(pipeline[:artifacts][:validate]).to include(success: true)
    expect(report[:registry_calls]).to eq(1)
    expect(report[:transport_calls]).to eq(2)
    expect(report[:usable]).to eq(success: true, value: 'ready')
    source = report.fetch(:usable_source)
    relative = source[:path].delete_prefix("#{report[:scaffold][:path]}/")
    expect(source[:sha256]).to eq(report[:after_files].fetch(relative))
    expect(source[:owner]).to eq('Legion::Extensions::VerifiedBuildProduct::Runners::Call')
    expect(report[:after_files].except('Gemfile.lock')).to eq(report[:before_files])
  end

  it 'retains a real project failure and refuses registration or a usable-product claim' do
    report = build('failing_product')
    expect(report[:scaffold]).to include(success: true)
    expect(report[:result]).to include(success: false, proposal: include(status: 'build_failed'))
    expect(report[:result][:pipeline][:errors]).to include(include(stage: 'implement', reason: 'project_review_failed'))
    diagnostic = report[:result][:pipeline][:errors].find { |error| error[:reason] == 'project_review_failed' }.fetch(:review_failure)
    expect(diagnostic[:phase]).to eq('project_specs')
    expect(diagnostic[:checks][:rspec]).to include(exit_code: 1, error: 'unverified_checks')
    measured = diagnostic[:checks][:rspec].fetch(:counts)
    expect(measured).to include(failures: 1, pending: 0, errors_outside_of_examples: 0)
    expect(measured[:examples]).to be_positive
    expect(report[:registry_calls]).to eq(0)
    expect(report[:transport_calls]).to eq(0)
    expect(report).not_to have_key(:usable)
    expect(report[:after_files].except('Gemfile.lock')).to eq(report[:before_files])
  end

  it 'reviews the complete generated batch against still-original files before publishing exact approved bytes' do
    report = build('generated_batch')
    expect(report[:result]).to include(success: true), failure_details(report)
    expect(report[:generation_calls]).to eq(2)
    expect(report[:review_calls]).to eq(1)
    expect(report[:registry_calls]).to eq(1)
    expect(report[:candidate_files].size).to eq(2)
    report[:candidate_files].each do |path, digest|
      expect(report[:at_review_files].fetch(path)).to eq(report[:before_files].fetch(path))
      expect(report[:at_review_files].fetch(path)).not_to eq(digest)
      expect(report[:after_files].fetch(path)).to eq(digest)
    end
    expect(report[:events]).to eq(%w[scaffold prepare generate generate review register])
    expect(report[:usable]).to eq(success: true, value: 'ready')
    source = report.fetch(:usable_source)
    relative = source[:path].delete_prefix("#{report[:scaffold][:path]}/")
    expect(source[:sha256]).to eq(report[:after_files].fetch(relative))
    expect(source[:owner]).to eq('Legion::Extensions::VerifiedBuildProduct::Runners::Call')
  end

  it 'leaves every generated stub unchanged when a later candidate fails actual independent preflight' do
    report = build('generated_rejected_second')
    expect(report[:result]).to include(success: false)
    expect(report[:generation_calls]).to eq(2)
    expect(report[:review_calls]).to eq(1)
    expect(report[:registry_calls]).to eq(0)
    expect(report[:transport_calls]).to eq(0)
    expect(report[:candidate_files].size).to eq(2)
    expect(report[:after_files].except('Gemfile.lock')).to eq(report[:before_files])
    expect(report[:result][:pipeline][:errors]).to include(include(stage: 'implement', reason: 'project_review_failed'))
  end
end
