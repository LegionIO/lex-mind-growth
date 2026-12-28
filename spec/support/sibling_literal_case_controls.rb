# frozen_string_literal: true

require 'prism'

# Test-only repaired client bodies for the heredoc pseudo-declaration panel.
# These are spec controls that never enter production packages or model prompts.
module SiblingLiteralCaseControls
  CLIENT_SOURCES = {
    # --- Native C cases ---
    'literal-c-parcel'      => <<~RUBY,
      module ParcelCheckout
        def self.call(grams:, prepaid:, **)
          return 0 if prepaid

          ParcelTariff.postage(grams: grams)
        end
      end
    RUBY
    'literal-c-calendar'    => <<~RUBY,
      module CalendarDigest
        def self.call(windows:, **)
          CalendarIntervals.coalesce(windows: windows)
        end
      end
    RUBY
    'literal-c-coupon'      => <<~RUBY,
      module BasketPayable
        def self.call(subtotal:, member:, **)
          discount = BasketCoupon.discount(subtotal: subtotal, member: member)
          subtotal - discount
        end
      end
    RUBY
    # --- Confirmation cases ---
    'literal-x-temperature' => <<~RUBY,
      module ThermalReport
        def self.call(celsius:, to:, **)
          case to
          when 'fahrenheit'
            ThermalUnit.to_fahrenheit(celsius: celsius)
          when 'rankine'
            ThermalUnit.to_fahrenheit(celsius: celsius) + 460
          end
        end
      end
    RUBY
    'literal-x-weighted'    => <<~RUBY,
      module StudentReport
        def self.call(scores:, weights:, mode:, **)
          case mode
          when 'weighted'
            GradeWeight.weighted(scores: scores, weights: weights)
          when 'top'
            scores.max
          end
        end
      end
    RUBY
    'literal-x-runlength'   => <<~RUBY,
      module StreamPacker
        def self.call(values:, op:, **)
          case op
          when 'encode'
            SequenceCodec.encode(values: values)
          when 'length'
            values.length
          end
        end
      end
    RUBY
    'literal-x-linefold'    => <<~RUBY,
      module DisplayFormatter
        def self.call(text:, width:, action:, **)
          case action
          when 'fold'
            TextWrapper.fold(text: text, width: width)
          when 'count'
            text.length
          end
        end
      end
    RUBY
    'literal-x-columns'     => <<~RUBY,
      module SheetFooter
        def self.call(rows:, op:, **)
          case op
          when 'columns'
            GridMath.column_sums(rows: rows)
          when 'flat'
            rows.flatten
          end
        end
      end
    RUBY
    'literal-x-ranking'     => <<~RUBY,
      module Leaderboard
        def self.call(scores:, mode:, **)
          case mode
          when 'dense'
            RankEngine.dense(scores: scores)
          when 'count'
            scores.size
          end
        end
      end
    RUBY
    'literal-x-recipe'      => <<~RUBY,
      module MealPrep
        def self.call(amounts:, factor:, action:, **)
          case action
          when 'scale'
            RecipePortions.scale(amounts: amounts, factor: factor)
          when 'total'
            amounts.sum
          end
        end
      end
    RUBY
    'literal-x-interval'    => <<~RUBY,
      module ScheduleConflict
        def self.call(a:, b:, check:, **)
          case check
          when 'overlap'
            IntervalSet.overlap?(a: a, b: b)
          when 'gap'
            b.first - a.last
          end
        end
      end
    RUBY
    'literal-x-elapsed'     => <<~RUBY,
      module TimerDisplay
        def self.call(seconds:, fmt:, **)
          case fmt
          when 'hms'
            DurationFormat.hms(seconds: seconds)
          when 'minutes'
            seconds / 60
          end
        end
      end
    RUBY
    'literal-x-tax'         => <<~RUBY,
      module InvoiceTotal
        def self.call(amount:, rate:, line:, **)
          case line
          when 'tax'
            TaxPolicy.compute(amount: amount, rate: rate)
          when 'net'
            amount
          end
        end
      end
    RUBY
    'literal-x-coords'      => <<~RUBY,
      module ProximityCheck
        def self.call(a:, b:, metric:, **)
          case metric
          when 'manhattan'
            GeoMeasure.manhattan(a: a, b: b)
          when 'origin'
            a.sum.abs
          end
        end
      end
    RUBY
    'literal-x-histogram'   => <<~RUBY,
      module DataProfile
        def self.call(values:, view:, **)
          case view
          when 'mode'
            FrequencyMap.most_common(values: values)
          when 'distinct'
            values.uniq.size
          end
        end
      end
    RUBY
    'literal-x-stabuniq'    => <<~RUBY,
      module TagCleaner
        def self.call(items:, op:, **)
          case op
          when 'unique'
            Deduplicator.unique_stable(items: items)
          when 'count'
            items.size
          end
        end
      end
    RUBY
    'literal-x-pagination'  => <<~RUBY,
      module PageSlice
        def self.call(page:, per_page:, total:, op:, **)
          case op
          when 'bounds'
            PageCalc.bounds(page: page, per_page: per_page, total: total)
          when 'pages'
            (total + per_page - 1) / per_page
          end
        end
      end
    RUBY
    'literal-x-breadcrumb'  => <<~RUBY,
      module BreadcrumbTrail
        def self.call(path:, view:, **)
          case view
          when 'segments'
            PathNormalizer.segments(path: path)
          when 'depth'
            path.count('/')
          end
        end
      end
    RUBY
    'literal-x-indent'      => <<~RUBY,
      module CodeBlock
        def self.call(lines:, mode:, **)
          case mode
          when 'dedent'
            IndentHelper.dedent(lines: lines)
          when 'count'
            lines.size
          end
        end
      end
    RUBY
    'literal-x-volume'      => <<~RUBY,
      module ContainerLabel
        def self.call(ml:, to:, op:, **)
          case op
          when 'convert'
            VolumeScale.convert(ml: ml, to: to)
          when 'raw'
            ml
          end
        end
      end
    RUBY
    'literal-x-rectclip'    => <<~RUBY,
      module ViewportClip
        def self.call(a:, b:, op:, **)
          case op
          when 'clip'
            RectMath.intersect(a: a, b: b)
          when 'area'
            (a[2] - a[0]) * (a[3] - a[1])
          end
        end
      end
    RUBY
    'literal-x-ballot'      => <<~RUBY,
      module ElectionResult
        def self.call(votes:, check:, **)
          case check
          when 'winner'
            VoteTally.majority(votes: votes)
          when 'turnout'
            votes.size
          end
        end
      end
    RUBY
    'literal-x-polynomial'  => <<~RUBY
      module CurveSample
        def self.call(coeffs:, x:, op:, **)
          case op
          when 'eval'
            PolyMath.evaluate(coeffs: coeffs, x: x)
          when 'degree'
            coeffs.size - 1
          end
        end
      end
    RUBY
  }.freeze

  # Meaningful but incorrect repairs retain the protected branch. Returning
  # the unchanged body is not a proposal and the native editor refuses it.
  INCORRECT_EXPRESSIONS = {
    'literal-c-parcel'      => ['ParcelTariff.postage(grams: grams)', 'grams * 100'],
    'literal-c-calendar'    => ['CalendarIntervals.coalesce(windows: windows)', 'windows.sort_by(&:first)'],
    'literal-c-coupon'      => ['BasketCoupon.discount(subtotal: subtotal, member: member)', '(member && subtotal.positive? ? 10 : 0)'],
    'literal-x-temperature' => ['ThermalUnit.to_fahrenheit(celsius: celsius)', 'celsius * 2 + 30'],
    'literal-x-weighted'    => ['GradeWeight.weighted(scores: scores, weights: weights)', 'scores.sum / weights.sum'],
    'literal-x-runlength'   => ['SequenceCodec.encode(values: values)', 'values.uniq.map { |value| [1, value] }'],
    'literal-x-linefold'    => ['TextWrapper.fold(text: text, width: width)', %q{text.scan(/.{1,#{width}}/).join(' ')}],
    'literal-x-columns'     => ['GridMath.column_sums(rows: rows)', 'rows.transpose.map(&:max)'],
    'literal-x-ranking'     => ['RankEngine.dense(scores: scores)', 'scores.map { |score| scores.sort.reverse.index(score) + 1 }'],
    'literal-x-recipe'      => ['RecipePortions.scale(amounts: amounts, factor: factor)', 'amounts.map { |amount| amount + factor }'],
    'literal-x-interval'    => ['IntervalSet.overlap?(a: a, b: b)', 'a.last == b.first'],
    'literal-x-elapsed'     => ['DurationFormat.hms(seconds: seconds)', "format('%02d:%02d', seconds / 60, seconds % 60)"],
    'literal-x-tax'         => ['TaxPolicy.compute(amount: amount, rate: rate)', 'amount * rate / 100 + 1'],
    'literal-x-coords'      => ['GeoMeasure.manhattan(a: a, b: b)', 'a.zip(b).sum { |x, y| (x - y)**2 }'],
    'literal-x-histogram'   => ['FrequencyMap.most_common(values: values)', 'values.min'],
    'literal-x-stabuniq'    => ['Deduplicator.unique_stable(items: items)', 'items.uniq.reverse'],
    'literal-x-pagination'  => ['PageCalc.bounds(page: page, per_page: per_page, total: total)', '[page * per_page, [per_page, total].min]'],
    'literal-x-breadcrumb'  => ['PathNormalizer.segments(path: path)', "path.split('/').reject(&:empty?).reverse"],
    'literal-x-indent'      => ['IndentHelper.dedent(lines: lines)', "lines.map { |line| line.sub(/^ /, '') }"],
    'literal-x-volume'      => ['VolumeScale.convert(ml: ml, to: to)', 'ml / 100'],
    'literal-x-rectclip'    => ['RectMath.intersect(a: a, b: b)', 'b'],
    'literal-x-ballot'      => ['VoteTally.majority(votes: votes)', 'votes.last'],
    'literal-x-polynomial'  => ['PolyMath.evaluate(coeffs: coeffs, x: x)', 'coeffs.each_with_index.sum { |coefficient, index| coefficient * x * index }']
  }.freeze

  def self.body(case_id:, correct: true)
    parsed = Prism.parse(CLIENT_SOURCES.fetch(case_id))
    raise ArgumentError, 'invalid literal client control' unless parsed.success?

    method = parsed.value.breadth_first_search { |node| node.is_a?(Prism::DefNode) && node.name == :call }
    body = method.body.slice
    return body if correct

    before, after = INCORRECT_EXPRESSIONS.fetch(case_id)
    raise ArgumentError, 'incorrect client control does not match its expression' unless body.include?(before)

    body.sub(before, after)
  end
end
