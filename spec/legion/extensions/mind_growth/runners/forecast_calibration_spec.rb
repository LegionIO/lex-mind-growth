# frozen_string_literal: true

RSpec.describe Legion::Extensions::MindGrowth::Runners::Analyzer, '.calibrate_forecast' do
  let(:misses) { [trial(index: 1), trial(index: 2)] }

  def trial(index:, focus: 'rollback', correct: false, withheld: false, **)
    { id: "answer-#{index}", forecast_id: "anchor-#{index}", predicted: withheld ? nil : focus, hit: withheld ? nil : correct,
      candidate: focus, candidate_hit: correct, follow_up: correct ? focus : 'upgrade' }
  end

  def calibrate(grades:, **)
    described_class.calibrate_forecast(focus: 'rollback', grades: grades)
  end

  it 'reports why the forecast was withheld and what is needed to recover' do
    messages = []
    allow(described_class.log).to receive(:debug) { |&message| messages << message.call }
    expect(calibrate(grades: misses)).to include(mode: :shadow)
    expect(messages).to include(a_string_including('focus=rollback mode=shadow reason=repeated_misses', 'hits_needed=2', 'duration_ms='))
  end

  it 'holds only the repeatedly wrong forecast and leaves other actions eligible' do
    expect(calibrate(grades: misses)).to include(mode: :shadow, reason: :repeated_misses, hits_needed: 2, evaluated: 2)
    expect(calibrate(grades: [trial(index: 1), trial(index: 2, focus: 'tests')])).to include(mode: :eligible, evaluated: 1)
    expect(calibrate(grades: [trial(index: 1), trial(index: 2, correct: true), trial(index: 3)])).to include(mode: :eligible, evaluated: 3)
    expect(calibrate(grades: [])).to include(mode: :eligible, evaluated: 0)
  end

  it 'ignores duplicate IDs, missing grades, invalid labels and inconsistent forecasts' do
    rows = [nil, *([trial(index: 1)] * 2), trial(index: 2).merge(forecast_id: 'anchor-1'),
            trial(index: 3).merge(hit: nil), trial(index: 4).merge(candidate_hit: 'false'),
            trial(index: 5).merge(forecast_id: nil), trial(index: 6).merge(predicted: 'upgrade')]
    expect(calibrate(grades: rows)).to include(mode: :eligible, evaluated: 1)
    expect(described_class.calibrate_forecast(focus: 'arbitrary prompt', grades: [])).to include(success: false, mode: :shadow)
    expect(calibrate(grades: Array.new(257, trial(index: 1)))).to include(success: false, mode: :shadow)
  end

  it 'requires two consecutive correct withheld trials and counts no withheld trial as a live success' do
    partial = misses + [trial(index: 3, withheld: true, correct: true)]
    interrupted = partial + [trial(index: 4, withheld: true)]
    expect(calibrate(grades: partial)).to include(mode: :shadow, withheld: 1, hits_needed: 1)
    expect(calibrate(grades: interrupted)).to include(mode: :shadow, withheld: 2, hits_needed: 2)
    restored = Legion::JSON.load(Legion::JSON.dump(interrupted))
    ready = restored + [trial(index: 5, withheld: true, correct: true), trial(index: 6, withheld: true, correct: true)]
    expect(calibrate(grades: ready)).to include(mode: :eligible, reason: :requalified, evaluated: 2, withheld: 4, hits_needed: 0)
    expect(calibrate(grades: ready + [trial(index: 7), trial(index: 8)])).to include(mode: :shadow, hits_needed: 2)
  end

  it 'does not grant a fresh trial from predictions issued before the pause' do
    expect(calibrate(grades: misses + [trial(index: 3, correct: true), trial(index: 4, correct: true)])).to include(mode: :shadow, hits_needed: 2)
  end

  it 'continues revalidation when old misses age out of the retained grade window' do
    remaining = [trial(index: 5, withheld: true, correct: true)]
    expect(calibrate(grades: remaining)).to include(mode: :shadow, hits_needed: 1, reason: :revalidating)
    remaining << trial(index: 6, withheld: true, correct: true)
    result = Legion::Extensions::MindGrowth::Client.new.calibrate_forecast(focus: :rollback, grades: remaining)
    expect(result).to include(mode: :eligible, hits_needed: 0)
    expect(result.to_s).not_to include('answer-', 'anchor-')
  end

  it 'keeps a partial pause when the window drops only the first miss' do
    first = trial(index: 3, withheld: true, correct: true)
    retained = [misses.last, first, first.dup]
    expect(calibrate(grades: retained)).to include(mode: :shadow, reason: :revalidating, evaluated: 1, withheld: 1, hits_needed: 1)

    restored = Legion::JSON.load(Legion::JSON.dump(retained))
    restored << trial(index: 4, withheld: true, correct: true)
    expect(calibrate(grades: restored)).to include(mode: :eligible, reason: :requalified, evaluated: 1, withheld: 2)
    expect(calibrate(grades: restored + [trial(index: 5, withheld: true)])).to include(mode: :eligible, hits_needed: 0)
  end

  it 'restarts the recovery streak after a withheld miss even when one earlier miss expired' do
    retained = [misses.last, trial(index: 3, withheld: true, correct: true), trial(index: 4, withheld: true)]
    expect(calibrate(grades: retained)).to include(mode: :shadow, hits_needed: 2)
    retained << trial(index: 5, correct: true)
    retained << trial(index: 6, withheld: true, correct: true)
    expect(calibrate(grades: retained)).to include(mode: :shadow, hits_needed: 1)
    retained << trial(index: 7, withheld: true, correct: true)
    expect(calibrate(grades: retained)).to include(mode: :eligible, reason: :requalified, evaluated: 2, withheld: 4)
  end

  describe 'forecast settings' do
    let(:policy) { { miss_limit: 1, recovery_hits: 3, max_grades: 4 } }

    around do |example|
      Legion::Settings.with_overlay(extensions: { mind_growth: { forecast_calibration: policy } }) { example.run }
    end

    it 'replays a fresh history for each call, honoring the configured pause and recovery' do
      grades = [trial(index: 1)] + (2..4).map { |n| trial(index: n, withheld: true, correct: true) }
      expect(calibrate(grades: grades.first(1))).to include(mode: :shadow, miss_limit: 1, recovery_hits: 3, hits_needed: 3)
      expect(calibrate(grades: grades.first(3))).to include(mode: :shadow, hits_needed: 1)
      expect(calibrate(grades: grades)).to include(mode: :eligible, reason: :requalified, evaluated: 1, withheld: 3)
      expect(calibrate(grades: [])).to include(mode: :eligible, reason: :monitoring, evaluated: 0, withheld: 0)
      expect(calibrate(grades: grades + [trial(index: 5)])).to include(success: false, reason: :invalid_input)
    end

    it 're-reads partial overrides without changing the extension defaults' do
      policy.replace(miss_limit: 3)
      expect(calibrate(grades: misses)).to include(mode: :eligible, recovery_hits: 2)
      policy.clear
      expect(calibrate(grades: misses)).to include(mode: :shadow, recovery_hits: 2)
      expect(policy).to be_empty
    end

    it 'rejects invalid or unreachable thresholds before considering any grades' do
      policy[:miss_limit] = 0
      expect { calibrate(grades: []) }.to raise_error(ArgumentError, /forecast_calibration.miss_limit/)
      policy.replace(max_grades: 1)
      expect { calibrate(grades: []) }.to raise_error(ArgumentError, /max_grades/)
    end
  end
end
