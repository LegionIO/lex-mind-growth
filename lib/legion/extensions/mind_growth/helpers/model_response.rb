# frozen_string_literal: true

require 'timeout'
require 'legion/logging'
require 'legion/json'
require 'legion/extensions/mind_growth/version'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        module ModelResponse
          include Legion::Logging::Helper
          include Legion::JSON::Helper

          private

          def llm_available?
            defined?(Legion::LLM) && Legion::LLM.respond_to?(:started?) && Legion::LLM.started?
          end

          # Keep the native reply and legacy chat-session contracts. Only transport
          # and decoding run here. Domain validation belongs to the requesting runner.
          def model_json(prompt:, caller:, operation:, **context)
            client = "lex-mind-growth/#{Legion::Extensions::MindGrowth::VERSION}"
            caller = caller.merge(client: client, user_agent: client, requested_by: { type: :service, identity: 'mind_growth', credential: :internal })
            # llm_chat requires a session and calls ask unconditionally, while chat also returns native replies.
            response = Legion::LLM.chat(message: prompt, caller: caller, debate: false, tools: [], tool_choice: { mode: :none }) # rubocop:disable Legion/HelperMigration/DirectLlm
            response = response.ask(prompt) if response.respond_to?(:ask) && !response.respond_to?(:content)
            content = model_content(response: response)
            return unless content.is_a?(String) && content.valid_encoding?

            cleaned = content.gsub(/```(?:json)?\s*\n?/, '').strip
            json_load(cleaned) unless cleaned.empty?
          rescue IOError, SystemCallError, Timeout::Error, Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: operation, **context)
            nil
          rescue StandardError => e
            # The optional model provider owns its transport error hierarchy.
            raise unless defined?(Legion::LLM::LLMError) && e.is_a?(Legion::LLM::LLMError)

            handle_exception(e, level: :warn, operation: operation, **context)
            nil
          end

          def model_content(response:)
            return response if response.is_a?(String)
            return response.content if response.respond_to?(:content)

            response = response.message if response.respond_to?(:message)
            return unless response.is_a?(Hash)

            message = response[:message] || response['message']
            nested = message[:content] || message['content'] if message.is_a?(Hash)
            response[:content] || response['content'] || nested || response[:response] || response['response']
          end
        end
      end
    end
  end
end
