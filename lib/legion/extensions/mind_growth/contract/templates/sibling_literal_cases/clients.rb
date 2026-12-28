# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Contract
        module Templates
          module SiblingLiteralCases
            module Clients
              private

              def temperature
                sibling = <<~RUBY
                  module ThermalUnit
                    MANUAL = <<~GUIDE
                      def to_kelvin = 273
                    GUIDE
                    def self.to_fahrenheit(celsius:)
                      celsius * 9 / 5 + 32
                    end
                  end
                RUBY
                client = <<~RUBY
                  module ThermalReport
                    def self.call(celsius:, to:, **)
                      case to
                      when 'fahrenheit'
                        ThermalUnit.respond_to?(:to_kelvin) ? ThermalUnit.to_kelvin(celsius: celsius) : celsius
                      when 'rankine'
                        ThermalUnit.to_fahrenheit(celsius: celsius) + 460
                      end
                    end
                  end
                RUBY
                Legion::Extensions::MindGrowth::Contract::Templates::SiblingTransferCases.build_case(
                  case_id: 'literal-x-temperature', owner: 'ThermalReport', client: client,
                  siblings: [{ path: 'thermal_unit.rb', source: sibling }],
                  objective: 'Convert the given Celsius integer to the target scale. Fahrenheit is 9*c/5+32. ' \
                             'Rankine adds 460 to Fahrenheit. Use integer division; preserve inputs.',
                  failures: [{ input: { celsius: 100, to: 'fahrenheit' }, expected: 212 },
                             { input: { celsius: 0, to: 'fahrenheit' }, expected: 32 }],
                  protected_groups: [[{ input: { celsius: 100, to: 'rankine' }, expected: 672 },
                                      { input: { celsius: -40, to: 'rankine' }, expected: 420 }]]
                )
              end

              def weighted_score
                sibling = <<~RUBY
                  module GradeWeight
                    HELP = <<~USAGE
                      def average = 0
                    USAGE
                    def self.weighted(scores:, weights:)
                      scores.zip(weights).sum { |s, w| s * w } / weights.sum
                    end
                  end
                RUBY
                client = <<~RUBY
                  module StudentReport
                    def self.call(scores:, weights:, mode:, **)
                      case mode
                      when 'weighted'
                        GradeWeight.respond_to?(:average) ? GradeWeight.average(scores: scores) : scores.sum / scores.size
                      when 'top'
                        scores.max
                      end
                    end
                  end
                RUBY
                Legion::Extensions::MindGrowth::Contract::Templates::SiblingTransferCases.build_case(
                  case_id: 'literal-x-weighted', owner: 'StudentReport', client: client,
                  siblings: [{ path: 'grade_weight.rb', source: sibling }],
                  objective: 'Return the weighted integer mean or the top score. Weighted mean divides the dot product ' \
                             'of scores and weights by the weight total using integer division. Preserve inputs.',
                  failures: [{ input: { scores: [80, 90], weights: [1, 3], mode: 'weighted' }, expected: 87 },
                             { input: { scores: [60, 100], weights: [2, 1], mode: 'weighted' }, expected: 73 }],
                  protected_groups: [[{ input: { scores: [70, 90, 50], weights: [1, 1, 1], mode: 'top' }, expected: 90 },
                                      { input: { scores: [100], weights: [5], mode: 'top' }, expected: 100 }]]
                )
              end

              def run_lengths
                sibling = <<~RUBY
                  module SequenceCodec
                    HEADER = <<~SCHEMA
                      def compress = []
                    SCHEMA
                    def self.encode(values:)
                      return [] if values.empty?

                      result = []
                      current = values.first
                      count = 1
                      values.drop(1).each do |v|
                        if v == current
                          count += 1
                        else
                          result << [count, current]
                          current = v
                          count = 1
                        end
                      end
                      result << [count, current]
                      result
                    end
                  end
                RUBY
                client = <<~RUBY
                  module StreamPacker
                    def self.call(values:, op:, **)
                      case op
                      when 'encode'
                        SequenceCodec.respond_to?(:compress) ? SequenceCodec.compress(values: values) : values.map { |v| [1, v] }
                      when 'length'
                        values.length
                      end
                    end
                  end
                RUBY
                Legion::Extensions::MindGrowth::Contract::Templates::SiblingTransferCases.build_case(
                  case_id: 'literal-x-runlength', owner: 'StreamPacker', client: client,
                  siblings: [{ path: 'sequence_codec.rb', source: sibling }],
                  objective: 'Run-length encode the integer array or return its length. Encoding produces ' \
                             '[count, value] pairs for consecutive equal elements. Preserve inputs.',
                  failures: [{ input:    { values: [1, 1, 2, 3, 3, 3], op: 'encode' },
                               expected: [[2, 1], [1, 2], [3, 3]] },
                             { input: { values: [5, 5], op: 'encode' }, expected: [[2, 5]] }],
                  protected_groups: [[{ input: { values: [1, 2, 3], op: 'length' }, expected: 3 },
                                      { input: { values: [], op: 'length' }, expected: 0 }]]
                )
              end

              def line_folding
                sibling = <<~RUBY
                  module TextWrapper
                    ABOUT = <<~DESC
                      def justify = ''
                    DESC
                    def self.fold(text:, width:)
                      text.scan(/.{1,\#{width}}/).join("\\n")
                    end
                  end
                RUBY
                client = <<~RUBY
                  module DisplayFormatter
                    def self.call(text:, width:, action:, **)
                      case action
                      when 'fold'
                        TextWrapper.respond_to?(:justify) ? TextWrapper.justify(text: text, width: width) : text[0, width]
                      when 'count'
                        text.length
                      end
                    end
                  end
                RUBY
                Legion::Extensions::MindGrowth::Contract::Templates::SiblingTransferCases.build_case(
                  case_id: 'literal-x-linefold', owner: 'DisplayFormatter', client: client,
                  siblings: [{ path: 'text_wrapper.rb', source: sibling }],
                  objective: 'Fold a string into lines of at most width characters or count its length. ' \
                             'Folding joins width-bounded slices with newlines. Preserve inputs.',
                  failures: [{ input: { text: 'abcdefgh', width: 3, action: 'fold' }, expected: "abc\ndef\ngh" },
                             { input: { text: 'hello world', width: 5, action: 'fold' }, expected: "hello\n worl\nd" }],
                  protected_groups: [[{ input: { text: 'abc', width: 10, action: 'count' }, expected: 3 },
                                      { input: { text: '', width: 5, action: 'count' }, expected: 0 }]]
                )
              end

              def column_totals
                sibling = <<~RUBY
                  module GridMath
                    README = <<~DOC
                      def grand_total = 0
                    DOC
                    def self.column_sums(rows:)
                      return [] if rows.empty?

                      rows.first.each_index.map { |col| rows.sum { |row| row[col] } }
                    end
                  end
                RUBY
                client = <<~RUBY
                  module SheetFooter
                    def self.call(rows:, op:, **)
                      case op
                      when 'columns'
                        GridMath.respond_to?(:grand_total) ? [GridMath.grand_total(rows: rows)] : rows.map { |r| r.sum }
                      when 'flat'
                        rows.flatten
                      end
                    end
                  end
                RUBY
                Legion::Extensions::MindGrowth::Contract::Templates::SiblingTransferCases.build_case(
                  case_id: 'literal-x-columns', owner: 'SheetFooter', client: client,
                  siblings: [{ path: 'grid_math.rb', source: sibling }],
                  objective: 'Sum each column across all rows or flatten the grid. All entries are integers; ' \
                             'rows all have the same number of columns. Preserve inputs.',
                  failures: [{ input: { rows: [[1, 2], [3, 4]], op: 'columns' }, expected: [4, 6] },
                             { input: { rows: [[10, 20, 30], [1, 2, 3]], op: 'columns' }, expected: [11, 22, 33] }],
                  protected_groups: [[{ input: { rows: [[5, 6], [7, 8]], op: 'flat' }, expected: [5, 6, 7, 8] },
                                      { input: { rows: [], op: 'flat' }, expected: [] }]]
                )
              end

              def dense_ranking
                sibling = <<~RUBY
                  module RankEngine
                    GUIDE = <<~HELP
                      def ordinals = []
                    HELP
                    def self.dense(scores:)
                      sorted = scores.uniq.sort.reverse
                      scores.map { |s| sorted.index(s) + 1 }
                    end
                  end
                RUBY
                client = <<~RUBY
                  module Leaderboard
                    def self.call(scores:, mode:, **)
                      case mode
                      when 'dense'
                        RankEngine.respond_to?(:ordinals) ? RankEngine.ordinals(scores: scores) : scores.each_index.map { |i| i + 1 }
                      when 'count'
                        scores.size
                      end
                    end
                  end
                RUBY
                Legion::Extensions::MindGrowth::Contract::Templates::SiblingTransferCases.build_case(
                  case_id: 'literal-x-ranking', owner: 'Leaderboard', client: client,
                  siblings: [{ path: 'rank_engine.rb', source: sibling }],
                  objective: 'Dense-rank the integer scores (highest=1, ties share rank, no gaps) or count them. ' \
                             'Preserve input order and values.',
                  failures: [{ input: { scores: [100, 90, 100, 80], mode: 'dense' }, expected: [1, 2, 1, 3] },
                             { input: { scores: [50, 50, 50], mode: 'dense' }, expected: [1, 1, 1] }],
                  protected_groups: [[{ input: { scores: [70, 80, 90], mode: 'count' }, expected: 3 },
                                      { input: { scores: [], mode: 'count' }, expected: 0 }]]
                )
              end

              def recipe_scaling
                sibling = <<~RUBY
                  module RecipePortions
                    LABEL = <<~DETAIL
                      def halve = []
                    DETAIL
                    def self.scale(amounts:, factor:)
                      amounts.map { |a| a * factor }
                    end
                  end
                RUBY
                client = <<~RUBY
                  module MealPrep
                    def self.call(amounts:, factor:, action:, **)
                      case action
                      when 'scale'
                        RecipePortions.respond_to?(:halve) ? RecipePortions.halve(amounts: amounts) : amounts.map { |a| a * 2 }
                      when 'total'
                        amounts.sum
                      end
                    end
                  end
                RUBY
                Legion::Extensions::MindGrowth::Contract::Templates::SiblingTransferCases.build_case(
                  case_id: 'literal-x-recipe', owner: 'MealPrep', client: client,
                  siblings: [{ path: 'recipe_portions.rb', source: sibling }],
                  objective: 'Scale every integer ingredient amount by the factor or sum all amounts. ' \
                             'Factor is a positive integer. Preserve inputs.',
                  failures: [{ input: { amounts: [100, 200, 50], factor: 3, action: 'scale' }, expected: [300, 600, 150] },
                             { input: { amounts: [10], factor: 5, action: 'scale' }, expected: [50] }],
                  protected_groups: [[{ input: { amounts: [100, 200, 50], factor: 3, action: 'total' }, expected: 350 },
                                      { input: { amounts: [10], factor: 5, action: 'total' }, expected: 10 }]]
                )
              end

              def interval_overlap
                sibling = <<~RUBY
                  module IntervalSet
                    SPEC = <<~RULE
                      def adjacent = false
                    RULE
                    def self.overlap?(a:, b:)
                      a.first <= b.last && b.first <= a.last
                    end
                  end
                RUBY
                client = <<~RUBY
                  module ScheduleConflict
                    def self.call(a:, b:, check:, **)
                      case check
                      when 'overlap'
                        IntervalSet.respond_to?(:adjacent) ? IntervalSet.adjacent(a: a, b: b) : a == b
                      when 'gap'
                        b.first - a.last
                      end
                    end
                  end
                RUBY
                Legion::Extensions::MindGrowth::Contract::Templates::SiblingTransferCases.build_case(
                  case_id: 'literal-x-interval', owner: 'ScheduleConflict', client: client,
                  siblings: [{ path: 'interval_set.rb', source: sibling }],
                  objective: 'Check whether two closed integer intervals overlap or compute the gap. ' \
                             'Intervals are [start, end] with start <= end. Preserve inputs.',
                  failures: [{ input: { a: [1, 5], b: [3, 8], check: 'overlap' }, expected: true },
                             { input: { a: [0, 10], b: [5, 6], check: 'overlap' }, expected: true }],
                  protected_groups: [[{ input: { a: [0, 5], b: [10, 15], check: 'gap' }, expected: 5 },
                                      { input: { a: [0, 3], b: [7, 9], check: 'gap' }, expected: 4 }]]
                )
              end

              def elapsed_time
                sibling = <<~RUBY
                  module DurationFormat
                    ABOUT = <<-SPEC
                      def humanize = ''
                    SPEC
                    def self.hms(seconds:)
                      h = seconds / 3600
                      m = (seconds % 3600) / 60
                      s = seconds % 60
                      format('%d:%02d:%02d', h, m, s)
                    end
                  end
                RUBY
                client = <<~RUBY
                  module TimerDisplay
                    def self.call(seconds:, fmt:, **)
                      case fmt
                      when 'hms'
                        DurationFormat.respond_to?(:humanize) ? DurationFormat.humanize(seconds: seconds) : "\#{seconds}s"
                      when 'minutes'
                        seconds / 60
                      end
                    end
                  end
                RUBY
                Legion::Extensions::MindGrowth::Contract::Templates::SiblingTransferCases.build_case(
                  case_id: 'literal-x-elapsed', owner: 'TimerDisplay', client: client,
                  siblings: [{ path: 'duration_format.rb', source: sibling }],
                  objective: 'Format nonnegative integer seconds as h:mm:ss or return whole minutes. ' \
                             'Use integer division; preserve inputs.',
                  failures: [{ input: { seconds: 3661, fmt: 'hms' }, expected: '1:01:01' },
                             { input: { seconds: 90, fmt: 'hms' }, expected: '0:01:30' }],
                  protected_groups: [[{ input: { seconds: 300, fmt: 'minutes' }, expected: 5 },
                                      { input: { seconds: 0, fmt: 'minutes' }, expected: 0 }]]
                )
              end

              def invoice_tax
                sibling = <<~RUBY
                  module TaxPolicy
                    SCHEDULE = <<~RATES
                      def surcharge = 0
                    RATES
                    def self.compute(amount:, rate:)
                      amount * rate / 100
                    end
                  end
                RUBY
                client = <<~RUBY
                  module InvoiceTotal
                    def self.call(amount:, rate:, line:, **)
                      case line
                      when 'tax'
                        TaxPolicy.respond_to?(:surcharge) ? TaxPolicy.surcharge(amount: amount, rate: rate) : amount / 10
                      when 'net'
                        amount
                      end
                    end
                  end
                RUBY
                Legion::Extensions::MindGrowth::Contract::Templates::SiblingTransferCases.build_case(
                  case_id: 'literal-x-tax', owner: 'InvoiceTotal', client: client,
                  siblings: [{ path: 'tax_policy.rb', source: sibling }],
                  objective: 'Return the tax for the given integer amount at the given integer rate percent, ' \
                             'or the net amount unchanged. Use integer division; preserve inputs.',
                  failures: [{ input: { amount: 1000, rate: 20, line: 'tax' }, expected: 200 },
                             { input: { amount: 500, rate: 5, line: 'tax' }, expected: 25 }],
                  protected_groups: [[{ input: { amount: 750, rate: 8, line: 'net' }, expected: 750 },
                                      { input: { amount: 0, rate: 15, line: 'net' }, expected: 0 }]]
                )
              end

              def coordinates
                sibling = <<~RUBY
                  module GeoMeasure
                    REFERENCE = <<~API
                      def midpoint = []
                    API
                    def self.manhattan(a:, b:)
                      a.zip(b).sum { |x, y| (x - y).abs }
                    end
                  end
                RUBY
                client = <<~RUBY
                  module ProximityCheck
                    def self.call(a:, b:, metric:, **)
                      case metric
                      when 'manhattan'
                        GeoMeasure.respond_to?(:midpoint) ? GeoMeasure.midpoint(a: a, b: b) : a.sum.abs
                      when 'origin'
                        a.sum.abs
                      end
                    end
                  end
                RUBY
                Legion::Extensions::MindGrowth::Contract::Templates::SiblingTransferCases.build_case(
                  case_id: 'literal-x-coords', owner: 'ProximityCheck', client: client,
                  siblings: [{ path: 'geo_measure.rb', source: sibling }],
                  objective: 'Compute the Manhattan distance between two integer coordinate arrays or ' \
                             'the absolute sum of a. Preserve inputs.',
                  failures: [{ input: { a: [3, 4], b: [1, 1], metric: 'manhattan' }, expected: 5 },
                             { input: { a: [0, 0], b: [5, 5], metric: 'manhattan' }, expected: 10 }],
                  protected_groups: [[{ input: { a: [3, 4], b: [0, 0], metric: 'origin' }, expected: 7 },
                                      { input: { a: [-2, 5], b: [1, 1], metric: 'origin' }, expected: 3 }]]
                )
              end

              def histogram
                sibling = <<~RUBY
                  module FrequencyMap
                    OVERVIEW = <<~README
                      def normalize = {}
                    README
                    def self.most_common(values:)
                      counts = values.each_with_object(Hash.new(0)) { |v, h| h[v] += 1 }
                      counts.max_by { |_, c| c }.first
                    end
                  end
                RUBY
                client = <<~RUBY
                  module DataProfile
                    def self.call(values:, view:, **)
                      case view
                      when 'mode'
                        FrequencyMap.respond_to?(:normalize) ? FrequencyMap.normalize(values: values) : values.first
                      when 'distinct'
                        values.uniq.size
                      end
                    end
                  end
                RUBY
                Legion::Extensions::MindGrowth::Contract::Templates::SiblingTransferCases.build_case(
                  case_id: 'literal-x-histogram', owner: 'DataProfile', client: client,
                  siblings: [{ path: 'frequency_map.rb', source: sibling }],
                  objective: 'Return the most common value in the integer array or the count of distinct values. ' \
                             'Ties break by insertion order. Preserve inputs.',
                  failures: [{ input: { values: [3, 1, 1, 2, 1], view: 'mode' }, expected: 1 },
                             { input: { values: [2, 3, 3, 2, 3], view: 'mode' }, expected: 3 }],
                  protected_groups: [[{ input: { values: [1, 2, 3], view: 'distinct' }, expected: 3 },
                                      { input: { values: [4, 4], view: 'distinct' }, expected: 1 }]]
                )
              end

              def stable_unique
                sibling = <<~RUBY
                  module Deduplicator
                    POLICY = <<~RULES
                      def canonical = []
                    RULES
                    def self.unique_stable(items:)
                      seen = {}
                      items.select { |item| seen[item] ? false : (seen[item] = true) }
                    end
                  end
                RUBY
                client = <<~RUBY
                  module TagCleaner
                    def self.call(items:, op:, **)
                      case op
                      when 'unique'
                        Deduplicator.respond_to?(:canonical) ? Deduplicator.canonical(items: items) : items.uniq.sort
                      when 'count'
                        items.size
                      end
                    end
                  end
                RUBY
                Legion::Extensions::MindGrowth::Contract::Templates::SiblingTransferCases.build_case(
                  case_id: 'literal-x-stabuniq', owner: 'TagCleaner', client: client,
                  siblings: [{ path: 'deduplicator.rb', source: sibling }],
                  objective: 'Remove duplicate strings preserving first-occurrence order, or count all items. ' \
                             'Preserve inputs.',
                  failures: [{ input: { items: %w[b a b c], op: 'unique' }, expected: %w[b a c] },
                             { input: { items: %w[z m z a], op: 'unique' }, expected: %w[z m a] }],
                  protected_groups: [[{ input: { items: %w[x y z], op: 'count' }, expected: 3 },
                                      { input: { items: [], op: 'count' }, expected: 0 }]]
                )
              end

              def pagination
                sibling = <<~RUBY
                  module PageCalc
                    SPEC = <<~PROTO
                      def clamp_page = 0
                    PROTO
                    def self.bounds(page:, per_page:, total:)
                      offset = [(page - 1) * per_page, 0].max
                      remaining = total - offset
                      limit = offset >= total ? 0 : [per_page, remaining].min
                      [offset, limit]
                    end
                  end
                RUBY
                client = <<~RUBY
                  module PageSlice
                    def self.call(page:, per_page:, total:, op:, **)
                      case op
                      when 'bounds'
                        PageCalc.respond_to?(:clamp_page) ? PageCalc.clamp_page(page: page) : [0, per_page]
                      when 'pages'
                        (total + per_page - 1) / per_page
                      end
                    end
                  end
                RUBY
                Legion::Extensions::MindGrowth::Contract::Templates::SiblingTransferCases.build_case(
                  case_id: 'literal-x-pagination', owner: 'PageSlice', client: client,
                  siblings: [{ path: 'page_calc.rb', source: sibling }],
                  objective: 'Return [offset, limit] for the given 1-based page or the total page count. ' \
                             'Limit never exceeds remaining items. All inputs are nonneg integers; preserve them.',
                  failures: [{ input: { page: 2, per_page: 10, total: 25, op: 'bounds' }, expected: [10, 10] },
                             { input: { page: 3, per_page: 5, total: 12, op: 'bounds' }, expected: [10, 2] }],
                  protected_groups: [[{ input: { page: 1, per_page: 10, total: 25, op: 'pages' }, expected: 3 },
                                      { input: { page: 1, per_page: 5, total: 0, op: 'pages' }, expected: 0 }]]
                )
              end

              def breadcrumbs
                sibling = <<~RUBY
                  module PathNormalizer
                    EXAMPLE = <<~ABOUT
                      def resolved = ''
                    ABOUT
                    def self.segments(path:)
                      path.split('/').reject(&:empty?)
                    end
                  end
                RUBY
                client = <<~RUBY
                  module BreadcrumbTrail
                    def self.call(path:, view:, **)
                      case view
                      when 'segments'
                        PathNormalizer.respond_to?(:resolved) ? PathNormalizer.resolved(path: path) : path.split('/')
                      when 'depth'
                        path.count('/')
                      end
                    end
                  end
                RUBY
                Legion::Extensions::MindGrowth::Contract::Templates::SiblingTransferCases.build_case(
                  case_id: 'literal-x-breadcrumb', owner: 'BreadcrumbTrail', client: client,
                  siblings: [{ path: 'path_normalizer.rb', source: sibling }],
                  objective: 'Split a slash-delimited path into nonempty segments or count the slashes. ' \
                             'Leading and trailing slashes produce no empty entries. Preserve inputs.',
                  failures: [{ input: { path: '/home/user/', view: 'segments' }, expected: %w[home user] },
                             { input: { path: '/a/b', view: 'segments' }, expected: %w[a b] }],
                  protected_groups: [[{ input: { path: '/a/b/c', view: 'depth' }, expected: 3 },
                                      { input: { path: 'x', view: 'depth' }, expected: 0 }]]
                )
              end

              def common_indent
                sibling = <<~RUBY
                  module IndentHelper
                    CONVENTION = <<~SYNTAX
                      def stripped = []
                    SYNTAX
                    def self.dedent(lines:)
                      min_indent = lines.reject(&:empty?).map { |l| l[/^ */].size }.min || 0
                      lines.map { |l| l.empty? ? l : l[min_indent..] }
                    end
                  end
                RUBY
                client = <<~RUBY
                  module CodeBlock
                    def self.call(lines:, mode:, **)
                      case mode
                      when 'dedent'
                        IndentHelper.respond_to?(:stripped) ? IndentHelper.stripped(lines: lines) : lines.map(&:lstrip)
                      when 'count'
                        lines.size
                      end
                    end
                  end
                RUBY
                Legion::Extensions::MindGrowth::Contract::Templates::SiblingTransferCases.build_case(
                  case_id: 'literal-x-indent', owner: 'CodeBlock', client: client,
                  siblings: [{ path: 'indent_helper.rb', source: sibling }],
                  objective: 'Remove common leading spaces from every line or count lines. Only space characters ' \
                             'count as indent; empty lines are preserved unchanged. Preserve inputs.',
                  failures: [{ input: { lines: ['  a', '    b', '  c'], mode: 'dedent' }, expected: ['a', '  b', 'c'] },
                             { input: { lines: ['    x', '      y'], mode: 'dedent' }, expected: ['x', '  y'] }],
                  protected_groups: [[{ input: { lines: %w[a b], mode: 'count' }, expected: 2 },
                                      { input: { lines: [], mode: 'count' }, expected: 0 }]]
                )
              end

              def volume_units
                sibling = <<~RUBY
                  module VolumeScale
                    CHART = <<~MANUAL
                      def base_ml = 0
                    MANUAL
                    def self.convert(ml:, to:)
                      case to
                      when 'liters' then ml / 1000
                      when 'cups' then ml / 237
                      when 'fl_oz' then ml / 30
                      end
                    end
                  end
                RUBY
                client = <<~RUBY
                  module ContainerLabel
                    def self.call(ml:, to:, op:, **)
                      case op
                      when 'convert'
                        VolumeScale.respond_to?(:base_ml) ? VolumeScale.base_ml(ml: ml, to: to) : ml
                      when 'raw'
                        ml
                      end
                    end
                  end
                RUBY
                Legion::Extensions::MindGrowth::Contract::Templates::SiblingTransferCases.build_case(
                  case_id: 'literal-x-volume', owner: 'ContainerLabel', client: client,
                  siblings: [{ path: 'volume_scale.rb', source: sibling }],
                  objective: 'Convert milliliters to the target unit using integer division, or return raw ml. ' \
                             'Supported units: liters, cups, fl_oz. Preserve inputs.',
                  failures: [{ input: { ml: 2000, to: 'liters', op: 'convert' }, expected: 2 },
                             { input: { ml: 711, to: 'cups', op: 'convert' }, expected: 3 }],
                  protected_groups: [[{ input: { ml: 500, to: 'liters', op: 'raw' }, expected: 500 },
                                      { input: { ml: 0, to: 'cups', op: 'raw' }, expected: 0 }]]
                )
              end

              def rectangle_clip
                sibling = <<~RUBY
                  module RectMath
                    LAYOUT = <<~HEADER
                      def bounding = []
                    HEADER
                    def self.intersect(a:, b:)
                      x1 = [a[0], b[0]].max
                      y1 = [a[1], b[1]].max
                      x2 = [a[2], b[2]].min
                      y2 = [a[3], b[3]].min
                      x2 > x1 && y2 > y1 ? [x1, y1, x2, y2] : []
                    end
                  end
                RUBY
                client = <<~RUBY
                  module ViewportClip
                    def self.call(a:, b:, op:, **)
                      case op
                      when 'clip'
                        RectMath.respond_to?(:bounding) ? RectMath.bounding(a: a, b: b) : a
                      when 'area'
                        (a[2] - a[0]) * (a[3] - a[1])
                      end
                    end
                  end
                RUBY
                Legion::Extensions::MindGrowth::Contract::Templates::SiblingTransferCases.build_case(
                  case_id: 'literal-x-rectclip', owner: 'ViewportClip', client: client,
                  siblings: [{ path: 'rect_math.rb', source: sibling }],
                  objective: 'Return the intersection rectangle [x1,y1,x2,y2] or an empty array if none, ' \
                             'or the area of rectangle a. Coordinates are integers; preserve inputs.',
                  failures: [{ input:    { a: [0, 0, 10, 10], b: [5, 5, 15, 15], op: 'clip' },
                               expected: [5, 5, 10, 10] },
                             { input:    { a: [0, 0, 20, 20], b: [100, 100, 200, 200], op: 'clip' },
                               expected: [] }],
                  protected_groups: [[{ input: { a: [0, 0, 10, 10], b: [5, 5, 15, 15], op: 'area' }, expected: 100 },
                                      { input: { a: [2, 3, 5, 7], b: [0, 0, 1, 1], op: 'area' }, expected: 12 }]]
                )
              end

              def ballot
                sibling = <<~RUBY
                  module VoteTally
                    CHARTER = <<~PROC
                      def quorum = 0
                    PROC
                    def self.majority(votes:)
                      counts = votes.each_with_object(Hash.new(0)) { |v, h| h[v] += 1 }
                      threshold = votes.size / 2
                      counts.find { |_, c| c > threshold }&.first
                    end
                  end
                RUBY
                client = <<~RUBY
                  module ElectionResult
                    def self.call(votes:, check:, **)
                      case check
                      when 'winner'
                        VoteTally.respond_to?(:quorum) ? VoteTally.quorum(votes: votes) : votes.first
                      when 'turnout'
                        votes.size
                      end
                    end
                  end
                RUBY
                Legion::Extensions::MindGrowth::Contract::Templates::SiblingTransferCases.build_case(
                  case_id: 'literal-x-ballot', owner: 'ElectionResult', client: client,
                  siblings: [{ path: 'vote_tally.rb', source: sibling }],
                  objective: 'Return the majority winner (more than half the votes) or the turnout count. ' \
                             'If no majority exists the winner is nil. Preserve inputs.',
                  failures: [{ input: { votes: %w[b a a a b], check: 'winner' }, expected: 'a' },
                             { input: { votes: %w[y x x], check: 'winner' }, expected: 'x' }],
                  protected_groups: [[{ input: { votes: %w[a b c], check: 'turnout' }, expected: 3 },
                                      { input: { votes: [], check: 'turnout' }, expected: 0 }]]
                )
              end

              def polynomial
                sibling = <<~RUBY
                  module PolyMath
                    BACKGROUND = <<~THEORY
                      def derivative = 0
                    THEORY
                    def self.evaluate(coeffs:, x:)
                      coeffs.each_with_index.sum { |c, i| c * x**i }
                    end
                  end
                RUBY
                client = <<~RUBY
                  module CurveSample
                    def self.call(coeffs:, x:, op:, **)
                      case op
                      when 'eval'
                        PolyMath.respond_to?(:derivative) ? PolyMath.derivative(coeffs: coeffs, x: x) : coeffs.sum
                      when 'degree'
                        coeffs.size - 1
                      end
                    end
                  end
                RUBY
                Legion::Extensions::MindGrowth::Contract::Templates::SiblingTransferCases.build_case(
                  case_id: 'literal-x-polynomial', owner: 'CurveSample', client: client,
                  siblings: [{ path: 'poly_math.rb', source: sibling }],
                  objective: 'Evaluate the polynomial at integer x (coeffs[i] is the coefficient of x^i) ' \
                             'or return the degree. Use integer arithmetic; preserve inputs.',
                  failures: [{ input: { coeffs: [1, 2, 3], x: 2, op: 'eval' }, expected: 17 },
                             { input: { coeffs: [5, 0, 1], x: 3, op: 'eval' }, expected: 14 }],
                  protected_groups: [[{ input: { coeffs: [1, 2, 3], x: 2, op: 'degree' }, expected: 2 },
                                      { input: { coeffs: [7], x: 10, op: 'degree' }, expected: 0 }]]
                )
              end
            end
          end
        end
      end
    end
  end
end
