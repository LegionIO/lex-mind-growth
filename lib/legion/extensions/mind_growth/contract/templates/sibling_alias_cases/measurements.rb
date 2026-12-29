# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Contract
        module Templates
          module SiblingAliasCases
            module Measurements
              private

              def pressure
                sibling = <<~RUBY
                  module PressureTable
                    class << self
                      def convert(value:, from:, to:)
                        pascal = case from
                                 when 'kpa' then value * 1000
                                 when 'bar' then value * 100_000
                                 when 'psi' then value * 6895
                                 else value
                                 end
                        case to
                        when 'kpa' then pascal / 1000
                        when 'bar' then pascal / 100_000
                        when 'psi' then pascal / 6895
                        else pascal
                        end
                      end
                      alias transform convert
                    end
                    def self.unit_name(unit:)
                      { 'kpa' => 'kilopascal', 'bar' => 'bar', 'psi' => 'psi', 'pa' => 'pascal' }.fetch(unit, unit)
                    end
                  end
                RUBY
                client = <<~RUBY
                  module PressureReport
                    def self.call(value:, from:, to:, mode:, **)
                      return PressureTable.unit_name(unit: to) if mode == 'name'
                      return value.zero? if mode == 'zero'

                      PressureTable.transform(value: value, from: to, to: from)
                    end
                  end
                RUBY
                alias_case(
                  name: 'pressure', panel: 'x', owner: 'PressureReport',
                  sibling: sibling, client: client,
                  objective: 'Convert a pressure value between units via pascal as intermediate. ' \
                             'Supported units: kpa (*1000), bar (*100000), psi (*6895), pa (identity). ' \
                             'Use integer division throughout.',
                  failures: [
                    { input: { value: 2, from: 'bar', to: 'kpa', mode: 'solve' }, expected: 200 },
                    { input: { value: 100, from: 'kpa', to: 'psi', mode: 'solve' }, expected: 14 }
                  ],
                  protected_groups: [
                    [{ input: { value: 0, from: 'bar', to: 'kpa', mode: 'name' }, expected: 'kilopascal' },
                     { input: { value: 0, from: 'pa', to: 'psi', mode: 'name' }, expected: 'psi' }],
                    [{ input: { value: 0, from: 'bar', to: 'kpa', mode: 'zero' }, expected: true },
                     { input: { value: 5, from: 'bar', to: 'kpa', mode: 'zero' }, expected: false }]
                  ]
                )
              end

              def dilution
                sibling = <<~RUBY
                  module ChemMix
                    class << self
                      def dilute(concentration:, volume:, added:)
                        return 0 if volume + added == 0

                        (concentration * volume) / (volume + added)
                      end
                      alias thin dilute
                    end
                    def self.total_volume(volume:, added:) = volume + added
                  end
                RUBY
                client = <<~RUBY
                  module DilutionCalc
                    def self.call(concentration:, volume:, added:, mode:, **)
                      return ChemMix.total_volume(volume: volume, added: added) if mode == 'total'
                      return added.zero? if mode == 'pure'

                      ChemMix.thin(concentration: concentration, volume: volume, added: 0)
                    end
                  end
                RUBY
                alias_case(
                  name: 'dilution', panel: 'x', owner: 'DilutionCalc',
                  sibling: sibling, client: client,
                  objective: 'Calculate concentration after dilution: (concentration * volume) / ' \
                             '(volume + added), using integer division. Returns 0 when total volume is zero.',
                  failures: [
                    { input: { concentration: 100, volume: 50, added: 50, mode: 'solve' }, expected: 50 },
                    { input: { concentration: 80, volume: 20, added: 60, mode: 'solve' }, expected: 20 }
                  ],
                  protected_groups: [
                    [{ input: { concentration: 50, volume: 30, added: 20, mode: 'total' }, expected: 50 },
                     { input: { concentration: 0, volume: 0, added: 0, mode: 'total' }, expected: 0 }],
                    [{ input: { concentration: 100, volume: 50, added: 0, mode: 'pure' }, expected: true },
                     { input: { concentration: 100, volume: 50, added: 10, mode: 'pure' }, expected: false }]
                  ]
                )
              end

              def triangular_distance
                sibling = <<~RUBY
                  module TriGrid
                    class << self
                      def distance(ax:, ay:, bx:, by:)
                        (ax - bx).abs + (ay - by).abs
                      end
                      alias span distance
                    end
                    def self.origin?(ax:, ay:) = ax.zero? && ay.zero?
                  end
                RUBY
                client = <<~RUBY
                  module GridNavigator
                    def self.call(ax:, ay:, bx:, by:, mode:, **)
                      return TriGrid.origin?(ax: ax, ay: ay) if mode == 'at_origin'
                      return [ax, ay, bx, by].max if mode == 'max_coord'

                      TriGrid.span(ax: ax, ay: ay, bx: bx, by: ay)
                    end
                  end
                RUBY
                alias_case(
                  name: 'triangular-distance', panel: 'x', owner: 'GridNavigator',
                  sibling: sibling, client: client,
                  objective: 'Compute Manhattan distance between two grid points: ' \
                             '|ax - bx| + |ay - by|. Coordinates are integers.',
                  failures: [
                    { input: { ax: 3, ay: 7, bx: 1, by: 2, mode: 'solve' }, expected: 7 },
                    { input: { ax: 0, ay: 5, bx: 0, by: 0, mode: 'solve' }, expected: 5 }
                  ],
                  protected_groups: [
                    [{ input: { ax: 0, ay: 0, bx: 5, by: 5, mode: 'at_origin' }, expected: true },
                     { input: { ax: 1, ay: 0, bx: 0, by: 0, mode: 'at_origin' }, expected: false }],
                    [{ input: { ax: 3, ay: 7, bx: 1, by: 2, mode: 'max_coord' }, expected: 7 },
                     { input: { ax: 0, ay: 0, bx: 0, by: 0, mode: 'max_coord' }, expected: 0 }]
                  ]
                )
              end

              def compass_turn
                sibling = <<~RUBY
                  module Compass
                    POINTS = { 'N' => 0, 'E' => 90, 'S' => 180, 'W' => 270 }.freeze
                    class << self
                      def bearing(from:, to:)
                        diff = (POINTS.fetch(to) - POINTS.fetch(from)) % 360
                        diff > 180 ? diff - 360 : diff
                      end
                      alias heading bearing
                    end
                    def self.opposite(dir:) = POINTS.key((POINTS.fetch(dir) + 180) % 360)
                  end
                RUBY
                client = <<~RUBY
                  module CompassRouter
                    def self.call(from:, to:, mode:, **)
                      return Compass.opposite(dir: from) if mode == 'reverse'
                      return from == to if mode == 'same'

                      Compass.heading(from: to, to: from)
                    end
                  end
                RUBY
                alias_case(
                  name: 'compass-turn', panel: 'x', owner: 'CompassRouter',
                  sibling: sibling, client: client,
                  objective: 'Calculate the signed turn angle between cardinal directions N/E/S/W. ' \
                             'Positive is clockwise, negative is counter-clockwise, range -180..180.',
                  failures: [
                    { input: { from: 'N', to: 'E', mode: 'solve' }, expected: 90 },
                    { input: { from: 'E', to: 'N', mode: 'solve' }, expected: -90 }
                  ],
                  protected_groups: [
                    [{ input: { from: 'N', to: 'E', mode: 'reverse' }, expected: 'S' },
                     { input: { from: 'E', to: 'N', mode: 'reverse' }, expected: 'W' }],
                    [{ input: { from: 'N', to: 'N', mode: 'same' }, expected: true },
                     { input: { from: 'N', to: 'S', mode: 'same' }, expected: false }]
                  ]
                )
              end

              def sample_bins
                sibling = <<~RUBY
                  module BinSpec
                    class << self
                      def assign(value:, edges:)
                        edges.each_with_index do |edge, i|
                          return i if value < edge
                        end
                        edges.size
                      end
                      alias bucket assign
                    end
                    def self.bin_count(edges:) = edges.size + 1
                  end
                RUBY
                client = <<~RUBY
                  module SampleBinner
                    def self.call(value:, edges:, mode:, **)
                      return BinSpec.bin_count(edges: edges) if mode == 'bins'
                      return edges.empty? if mode == 'flat'

                      BinSpec.bucket(value: value, edges: edges) + 1
                    end
                  end
                RUBY
                alias_case(
                  name: 'sample-bins', panel: 'x', owner: 'SampleBinner',
                  sibling: sibling, client: client,
                  objective: 'Assign a value to a histogram bin. Edges are sorted ascending; ' \
                             'return the index of the first edge the value is strictly less than, ' \
                             'or edges.size if it exceeds all.',
                  failures: [
                    { input: { value: 15, edges: [10, 20, 30], mode: 'solve' }, expected: 1 },
                    { input: { value: 35, edges: [10, 20, 30], mode: 'solve' }, expected: 3 }
                  ],
                  protected_groups: [
                    [{ input: { value: 0, edges: [10, 20], mode: 'bins' }, expected: 3 },
                     { input: { value: 0, edges: [], mode: 'bins' }, expected: 1 }],
                    [{ input: { value: 0, edges: [], mode: 'flat' }, expected: true },
                     { input: { value: 0, edges: [1], mode: 'flat' }, expected: false }]
                  ]
                )
              end
            end
          end
        end
      end
    end
  end
end
