# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Contract
        module Templates
          module CodegenSibling
            # The probed source must shadow the installed helper only in this
            # fresh worker. Capture actual request bytes, never a reconstructed delta.
            CAUSAL_PROBE = <<~'RUBY'
              # frozen_string_literal: true

              require 'digest/sha2'
              require 'legion/json'
              require 'legion/logging'
              require 'legion/settings'
              require 'legion/extensions/mind_growth/settings'

              candidate = File.expand_path(ENV.fetch('GROWTH_CANDIDATE_A'))
              $LOAD_PATH.unshift(File.join(Dir.pwd, 'lib'))
              require 'legion/extensions/codegen/helpers/sibling_context'
              location = Legion::Extensions::Codegen::Helpers::SiblingContext.instance_method(:defined_method_lines).source_location.first
              raise 'wrong context source in causal probe' unless File.realpath(location) == File.realpath(candidate)

              require 'legion/extensions/mind_growth/helpers/canary'
              require 'legion/extensions/mind_growth/helpers/sibling_repair_evidence'
              require 'legion/extensions/mind_growth/helpers/sibling_repair_invocation'

              fixture = Legion::JSON.load(File.binread(ENV.fetch('GROWTH_CAUSAL_FIXTURE')))

              reader = Legion::Extensions::MindGrowth::Helpers::Canary.new
              scope = { objective: fixture.fetch(:objective), sibling_evidence: fixture.slice(:code, :siblings) }
              variables = { scope: scope, evidence: {}, sources: {}, contract: { requirements: { task: scope[:objective] } },
                            limits: { input_bytes: 131_072 }, location: { path: 'lib/legion/extensions/codegen/helpers/sibling_validation.rb' },
                            decision: {}, target_statement: nil }
              variables.each { |name, value| reader.instance_variable_set(:"@#{name}", value) }
              packet = Legion::Extensions::MindGrowth::Helpers::SiblingRepairInvocation.capture(scope: scope) do
                { success: true, input: reader.send(:request_input), mechanism: {} }
              end
              raise 'native sibling call was not observed' unless packet[:success]

              File.binwrite(ENV.fetch('GROWTH_CAUSAL_OUT'), Legion::JSON.dump(packet))
            RUBY
          end
        end
      end
    end
  end
end
