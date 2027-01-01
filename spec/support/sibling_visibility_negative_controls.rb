# frozen_string_literal: true

# Test-only counterexamples: neither edit may erase the public API after a
# private directive. Positive qualification comes from the production template.
module SiblingVisibilityNegativeControls
  TRUNCATED = {
    context:  'declarations = [source.to_s.lines].flat_map { |lines| ' \
              'lines.take(lines.find_index(lines.grep(/^ *private[ \t]*\r?$/).first) || lines.length).grep(/^ *def [A-Za-z_]/) }',
    feedback: 'names = text.scan(/^ *private[ \t]*\r?$.*|^ *def (?:self\.)?([a-z_]\w*[?!]?)/m).flatten.compact'
  }.freeze
end
