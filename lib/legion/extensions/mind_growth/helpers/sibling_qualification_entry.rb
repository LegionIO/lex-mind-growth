# frozen_string_literal: true

# Discovery can require every helper. Only the isolated executable owns stdin.
return unless $PROGRAM_NAME == __FILE__

require 'json'

request = JSON.parse($stdin.read, symbolize_names: true)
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
$stdout.write(JSON.generate(observations))
