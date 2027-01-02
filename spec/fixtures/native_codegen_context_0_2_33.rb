# frozen_string_literal: true

module Legion
  module Extensions
    module Codegen
      module Helpers
        # Read-only context supplied to an existing-file proposal. Keep the
        # declarations separate from the consumer that checks a returned edit.
        module SiblingContext
          extend self

          def sibling_api_contract(siblings:, **)
            entries = siblings.map do |sibling|
              methods = defined_method_lines(source: sibling[:source])
              entry = "Sibling file: #{sibling[:path]}#{"\n#{methods.join("\n")}" unless methods.empty?}"
              if Array(sibling[:api_removed]).any?
                entry << "\nThis sibling's earlier proposal REMOVED these previously defined methods: #{Array(sibling[:api_removed]).join(', ')}."
                entry << ' Do not call them; use only the methods listed above.'
              end
              entry << "\nThis sibling's earlier proposal ADDED these new methods: #{Array(sibling[:api_added]).join(', ')}." if Array(sibling[:api_added]).any?

              entry
            end
            <<~PROMPT
              This issue spans multiple files. The sibling files below belong to the same change and are read-only context.
              If your edit calls or references an API owned by a sibling file, use exactly the names and signatures listed for that file.
              Do not invent, rename, or re-declare sibling methods inside the target file.
              #{entries.join("\n")}
            PROMPT
          end

          module_function :sibling_api_contract
          public :sibling_api_contract

          private

          def defined_method_lines(source:)
            declarations = source.to_s.lines.grep(/^ *def [A-Za-z_]/)
            declarations.map { |line| line.strip.sub(/\s+\|.*\z/, '') }
          end
        end
      end
    end
  end
end
