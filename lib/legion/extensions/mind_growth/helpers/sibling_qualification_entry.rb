# frozen_string_literal: true

# Discovery can require every helper. Only the isolated executable owns stdin.
return unless $PROGRAM_NAME == __FILE__

require 'legion/json'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        module SiblingQualificationEntry
          extend Legion::JSON::Helper

          def self.call(**)
            request = json_load($stdin.read)
            require File.join(Dir.pwd, 'candidate.rb')
            observations = request.fetch(:inputs).map do |arguments|
              original = Marshal.dump(arguments)
              output = case request.fetch(:role)
                       when 'context'
                         Legion::Extensions::Codegen::Helpers::SiblingContext.sibling_api_contract(**arguments)
                       when 'feedback'
                         Legion::Extensions::Codegen::Helpers::SiblingValidation.cross_file_api_mismatches(**arguments)
                       else
                         raise ArgumentError, 'unknown sibling qualification role'
                       end
              { output: output, unchanged: original == Marshal.dump(arguments) }
            end
            $stdout.write(json_dump(observations))
          end
        end
      end
    end
  end
end

Legion::Extensions::MindGrowth::Helpers::SiblingQualificationEntry.call
