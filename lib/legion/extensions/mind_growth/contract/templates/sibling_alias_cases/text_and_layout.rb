# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Contract
        module Templates
          module SiblingAliasCases
            module TextAndLayout
              private

              def wrapping
                sibling = <<~RUBY
                  module BoxSurface
                    class << self
                      def area(l:, w:, h:)
                        2 * (l * w + w * h + h * l)
                      end
                      alias wrap_area area
                    end
                    def self.volume(l:, w:, h:) = l * w * h
                  end
                RUBY
                client = <<~RUBY
                  module WrapEstimator
                    def self.call(l:, w:, h:, mode:, **)
                      return BoxSurface.volume(l: l, w: w, h: h) if mode == 'volume'
                      return l + w + h if mode == 'perimeter'

                      BoxSurface.wrap_area(l: l, w: w, h: 0)
                    end
                  end
                RUBY
                alias_case(
                  name: 'wrapping', panel: 'x', owner: 'WrapEstimator',
                  sibling: sibling, client: client,
                  objective: 'Calculate wrapping paper area for a box: 2*(l*w + w*h + h*l). ' \
                             'All dimensions are non-negative integers.',
                  failures: [
                    { input: { l: 3, w: 4, h: 5, mode: 'solve' }, expected: 94 },
                    { input: { l: 2, w: 2, h: 2, mode: 'solve' }, expected: 24 }
                  ],
                  protected_groups: [
                    [{ input: { l: 3, w: 4, h: 5, mode: 'volume' }, expected: 60 },
                     { input: { l: 1, w: 1, h: 1, mode: 'volume' }, expected: 1 }],
                    [{ input: { l: 3, w: 4, h: 5, mode: 'perimeter' }, expected: 12 },
                     { input: { l: 0, w: 0, h: 0, mode: 'perimeter' }, expected: 0 }]
                  ]
                )
              end

              def initials
                sibling = <<~RUBY
                  module NameFormat
                    class << self
                      def initials(parts:)
                        parts.map { |p| p[0]&.upcase }.compact.join('.')
                      end
                      alias monogram initials
                    end
                    def self.full_name(parts:) = parts.join(' ')
                  end
                RUBY
                client = <<~RUBY
                  module BadgeWriter
                    def self.call(parts:, mode:, **)
                      return NameFormat.full_name(parts: parts) if mode == 'full'
                      return parts.size if mode == 'count'

                      NameFormat.monogram(parts: parts.reverse)
                    end
                  end
                RUBY
                alias_case(
                  name: 'initials', panel: 'x', owner: 'BadgeWriter',
                  sibling: sibling, client: client,
                  objective: 'Extract dot-separated uppercase initials from name parts. ' \
                             'Take the first character of each part, upcase it, and join with dots.',
                  failures: [
                    { input: { parts: %w[John Robert Smith], mode: 'solve' }, expected: 'J.R.S' },
                    { input: { parts: %w[Alice Wong], mode: 'solve' }, expected: 'A.W' }
                  ],
                  protected_groups: [
                    [{ input: { parts: %w[Jane Doe], mode: 'full' }, expected: 'Jane Doe' },
                     { input: { parts: %w[Bob], mode: 'full' }, expected: 'Bob' }],
                    [{ input: { parts: %w[A B C], mode: 'count' }, expected: 3 },
                     { input: { parts: [], mode: 'count' }, expected: 0 }]
                  ]
                )
              end

              def quoted_words
                sibling = <<~RUBY
                  module QuoteParser
                    class << self
                      def extract_quoted(text:)
                        text.scan(/"([^"]*)"/).flatten
                      end
                      alias parse extract_quoted
                    end
                    def self.char_count(text:) = text.length
                  end
                RUBY
                client = <<~RUBY
                  module QuoteCounter
                    def self.call(text:, mode:, **)
                      return QuoteParser.char_count(text: text) if mode == 'chars'
                      return text.empty? if mode == 'blank'

                      QuoteParser.parse(text: text).size
                    end
                  end
                RUBY
                alias_case(
                  name: 'quoted-words', panel: 'x', owner: 'QuoteCounter',
                  sibling: sibling, client: client,
                  objective: 'Extract all double-quoted substrings from the text. Return an array of ' \
                             'the contents between each pair of double-quote characters, in order.',
                  failures: [
                    { input:    { text: 'She said "hello" and "goodbye"', mode: 'solve' },
                      expected: %w[hello goodbye] },
                    { input:    { text: 'Just "one" here', mode: 'solve' },
                      expected: ['one'] }
                  ],
                  protected_groups: [
                    [{ input: { text: 'hello world', mode: 'chars' }, expected: 11 },
                     { input: { text: '', mode: 'chars' }, expected: 0 }],
                    [{ input: { text: 'test', mode: 'blank' }, expected: false },
                     { input: { text: '', mode: 'blank' }, expected: true }]
                  ]
                )
              end

              def cell_padding
                sibling = <<~RUBY
                  module CellFormat
                    class << self
                      def pad(value:, width:)
                        s = value.to_s
                        s.length >= width ? s : s + ' ' * (width - s.length)
                      end
                      alias justify pad
                    end
                    def self.truncate(value:, width:) = value.to_s[0, width]
                  end
                RUBY
                client = <<~RUBY
                  module TableRenderer
                    def self.call(value:, width:, mode:, **)
                      return CellFormat.truncate(value: value, width: width) if mode == 'truncate'
                      return value.to_s.length if mode == 'measure'

                      CellFormat.justify(value: value, width: value.to_s.length)
                    end
                  end
                RUBY
                alias_case(
                  name: 'cell-padding', panel: 'x', owner: 'TableRenderer',
                  sibling: sibling, client: client,
                  objective: 'Right-pad a value with spaces to exactly the given width. If the string ' \
                             'representation is already at least that wide, return it unchanged.',
                  failures: [
                    { input: { value: 'hi', width: 5, mode: 'solve' }, expected: 'hi   ' },
                    { input: { value: 42, width: 6, mode: 'solve' }, expected: '42    ' }
                  ],
                  protected_groups: [
                    [{ input: { value: 'hello', width: 3, mode: 'truncate' }, expected: 'hel' },
                     { input: { value: 'x', width: 5, mode: 'truncate' }, expected: 'x' }],
                    [{ input: { value: 'test', width: 0, mode: 'measure' }, expected: 4 },
                     { input: { value: '', width: 0, mode: 'measure' }, expected: 0 }]
                  ]
                )
              end

              def path_navigation
                sibling = <<~RUBY
                  module PathRules
                    class << self
                      def normalize(segments:)
                        result = []
                        segments.each do |seg|
                          case seg
                          when '..' then result.pop
                          when '.', '' then next
                          else result << seg
                          end
                        end
                        result.join('/')
                      end
                      alias resolve normalize
                    end
                    def self.depth(segments:) = segments.reject { |s| s == '..' || s == '.' || s == '' }.size
                  end
                RUBY
                client = <<~RUBY
                  module PathNavigator
                    def self.call(segments:, mode:, **)
                      return PathRules.depth(segments: segments) if mode == 'depth'
                      return segments.size if mode == 'raw_count'

                      PathRules.resolve(segments: segments.uniq.reject { |s| s == '..' })
                    end
                  end
                RUBY
                alias_case(
                  name: 'path-navigation', panel: 'x', owner: 'PathNavigator',
                  sibling: sibling, client: client,
                  objective: 'Normalize a path by processing segments left to right: ".." pops the ' \
                             'previous segment, "." and empty strings are skipped, others are kept. ' \
                             'Join the remaining segments with forward slashes.',
                  failures: [
                    { input:    { segments: %w[home user .. admin], mode: 'solve' },
                      expected: 'home/admin' },
                    { input:    { segments: ['a', '.', 'b', '..', 'c'], mode: 'solve' },
                      expected: 'a/c' }
                  ],
                  protected_groups: [
                    [{ input: { segments: ['x', 'y', '..'], mode: 'depth' }, expected: 2 },
                     { input: { segments: ['a'], mode: 'depth' }, expected: 1 }],
                    [{ input: { segments: %w[a b c], mode: 'raw_count' }, expected: 3 },
                     { input: { segments: [], mode: 'raw_count' }, expected: 0 }]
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
