# frozen_string_literal: true

require 'tmpdir'
require_relative '../../../../support/verified_build/fixture'

RSpec.describe 'Verified generated build integrity' do
  around do |example|
    Dir.mktmpdir('generated-build-integrity-', Etc.systmpdir) do |directory|
      @directory = File.realpath(directory)
      example.run
    end
  end

  def run_build(scenario)
    report = VerifiedBuildSupport::Fixture.new(directory: @directory).run(scenario: scenario)
    %i[before_files after_files].each { |key| report[key] = report.fetch(key).transform_keys(&:to_s) }
    report
  end

  def expect_held(report)
    expect(report.fetch(:result)).to include(success: false)
    expect(report.fetch(:registry_calls)).to eq(0)
    expect(report.dig(:result, :proposal, :status).to_s).not_to eq('passing')
    expect(report.dig(:result, :pipeline, :artifacts)).not_to have_key(:register)
  end

  def without_lock(files)
    files.except('Gemfile.lock')
  end

  it 'admits exactly the locally prepared lock while retaining the approved multi-file project' do
    report = run_build('fresh_lock')
    expect(report.fetch(:before_files)).not_to have_key('Gemfile.lock')
    expect(report.fetch(:after_files)).to have_key('Gemfile.lock')
    expect(without_lock(report[:after_files])).to eq(report[:before_files])
    expect(report.fetch(:result)).to include(success: true)
    expect(report.fetch(:registry_calls)).to eq(1)
    preparation = report.dig(:result, :pipeline, :artifacts, :implement, :preparation)
    expect(preparation).to include(success: true, created_lock: true, lock_sha256: report[:after_files]['Gemfile.lock'])
    review = report.dig(:result, :pipeline, :artifacts, :implement, :review)
    expect(review).to include(success: true, verdict: 'approve')
    expect(review.fetch(:input_pins).transform_keys(&:to_s)).to eq(report[:after_files])
    expect(report.fetch(:review_calls)).to eq(1)
  end

  %w[stale_source stale_spec stale_project unexpected_file].each do |scenario|
    it "holds #{scenario} after the real independent project review without overwriting the intervening edit" do
      report = run_build(scenario)
      expect_held(report)
      expect(report.fetch(:review_calls)).to eq(1)
      path = report.fetch(:mutated_path)
      expected = without_lock(report.fetch(:before_files)).merge(path => report.fetch(:mutation_sha256))
      expect(without_lock(report.fetch(:after_files))).to eq(expected)
      expect(report[:after_files].fetch(path)).to eq(report[:mutation_sha256])
    end
  end

  %w[extra_review_source alias_review_source alias_review_pins wrong_review_project wrong_review_specs].each do |scenario|
    it "refuses #{scenario} rather than publishing under another project or partial source approval" do
      report = run_build(scenario)
      expect_held(report)
      expect(report.fetch(:review_calls)).to eq(1)
      expect(without_lock(report.fetch(:after_files))).to eq(report.fetch(:before_files))
      errors = report.dig(:result, :pipeline, :errors)
      expect(errors).to include(include(stage: 'implement', reason: 'project_review_failed'))
    end
  end

  %w[prepare_gemfile prepare_spec prepare_extra_file].each do |scenario|
    it "rejects #{scenario} as additional preparation authority before any project review" do
      report = run_build(scenario)
      expect_held(report)
      expect(report.fetch(:review_calls)).to eq(0)
      expected = report.fetch(:before_files).merge(report.fetch(:mutated_path) => report.fetch(:mutation_sha256))
      expect(without_lock(report.fetch(:after_files))).to eq(expected)
      errors = report.dig(:result, :pipeline, :errors)
      expect(errors).to include(include(stage: 'implement', reason: 'stale_project_preparation'))
    end
  end

  it 'preserves an existing local project when no exact operator implementation grant was supplied' do
    report = run_build('ungranted_existing')
    expect_held(report)
    expect(report.fetch(:after_files)).to eq(report.fetch(:before_files))
    expect(report.fetch(:review_calls)).to eq(0)
    expect(report.dig(:result, :pipeline, :errors)).to include(include(stage: 'scaffold', reason: 'operator_implementation_required'))
  end
end
