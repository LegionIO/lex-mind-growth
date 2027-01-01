# frozen_string_literal: true

require 'logger'
require 'tmpdir'
require 'legion/llm'
require 'legion/extensions/llm/vllm'
require 'legion/extensions/llm/vllm/helpers/callable'

# Public inference, Request, Router, Selection and provider run unchanged.
# Only the provider's final HTTP adapter supplies deterministic business data.
class NativeStructuredTransport
  attr_writer :responder
  attr_reader :request_ids

  def initialize(route:, limit:, &responder)
    @route = route
    @limit = limit
    @responder = responder
    @request_ids = {}
    Legion::Settings.merge_settings(:extensions, { llm: Legion::Extensions::Llm.default_settings })
    @callable = Legion::Extensions::Llm::Vllm::Helpers::Callable.new(
      instance_cfg: { name: route.fetch(:instance), vllm_api_base: 'https://growth-review.example', tier: :local },
      logger:       Logger.new(File::NULL)
    )
    install_http_fixture
    activate
  end

  # This observer always invokes the original native method with unchanged args.
  def invoke(arguments:, &)
    raise 'overlapping fixture inference' if @arguments

    @arguments = arguments
    previous_calls = @callable.call_count
    result = Dir.mktmpdir('growth-native-metering-') do |directory|
      Legion::Settings.with_overlay(
        transport: { connected: false },
        llm:       { pipeline_async_post_steps: false, metering: { spool: { path: File.join(directory, 'events.jsonl') } } }, &
      )
    end
    raise 'native route did not make exactly one logical dispatch' unless @callable.call_count == previous_calls + 1

    metadata = if result.respond_to?(:request_id)
                 { request_id: result.request_id, routing: result.routing, tokens: result.tokens, stop: result.stop }
               else
                 result.fetch(:metadata)
               end
    actual_route = metadata.fetch(:routing)
    raise 'native receipt selected a different route' unless @route.all? { |key, value| actual_route[key].to_s == value.to_s }

    request_id = metadata.fetch(:request_id)
    raise 'native receipt has no request identity' unless request_id.is_a?(String) && !request_id.empty?

    @request_ids[@fixture_id] = request_id
    result
  ensure
    @arguments = nil
    @fixture_id = nil
  end

  def close
    inventory::Registry.remove_instance(instance_key: @key, publisher_token: @token) if @token
    @http_stubs.verify_stubbed_calls if @callable.call_count.positive?
  end

  private

  def inventory = Legion::Extensions::Llm::Inventory

  def install_http_fixture
    @http_stubs = Faraday::Adapter::Test::Stubs.new do |stub|
      stub.post('/v1/chat/completions') do |environment|
        wire = Legion::JSON.load(environment.body)
        raise 'provider received the wrong model or limit' unless wire[:model] == @route[:model] && wire[:max_tokens] == @limit

        response = @responder.call(submitted_arguments(wire: wire))
        @fixture_id = response.fetch(:fixture_id)
        body = { model:   @route.fetch(:model),
                 choices: [{ message: { role: 'assistant', content: Legion::JSON.dump(response.fetch(:data)) }, finish_reason: 'stop' }],
                 usage:   { prompt_tokens: 7, completion_tokens: 64 } }
        [200, { 'content-type' => 'application/json' }, Legion::JSON.dump(body)]
      end
    end
    @callable.send(:provider).connection.connection.builder.adapter :test, @http_stubs
  end

  def submitted_arguments(wire:)
    expected = admitted_messages
    messages = wire.fetch(:messages)
    actual = messages.reject { |message| message.fetch(:role).to_s == 'system' }.map { |message| message.slice(:role, :content) }
    raise 'provider wire changed or lost admitted message bytes' unless actual == expected

    verify_system_instructions(messages: messages)
    @arguments.merge(messages: actual, model: wire.fetch(:model), max_tokens: wire.fetch(:max_tokens),
                     caller_max_tokens: @arguments[:max_tokens])
  end

  def admitted_messages
    submitted = @arguments[:messages] || [{ role: :user, content: @arguments[:message] }]
    expected = submitted.reject { |message| message.fetch(:role).to_s == 'system' }.map do |message|
      { role: message.fetch(:role).to_s, content: message.fetch(:content) }
    end
    unless expected.any? && expected.all? { |message| message[:content].is_a?(String) && !message[:content].empty? }
      raise 'fixture requires admitted message bytes'
    end

    expected
  end

  def verify_system_instructions(messages:)
    systems = messages.select { |message| message.fetch(:role).to_s == 'system' }.map { |message| message.fetch(:content) }
    raise 'provider wire has invalid system content' unless systems.all?(String)

    instructions = @arguments.fetch(:messages).select { |message| message.fetch(:role).to_s == 'system' }.map { |message| message.fetch(:content) }
    instructions << @arguments[:system] if @arguments[:system]
    return if instructions.all? { |content| content.is_a?(String) && systems.join("\n\n").include?(content.strip) }

    raise 'provider wire lost the admitted system instructions'
  end

  def activate
    @key = inventory::Identity::InstanceKey.new(provider_family: @route.fetch(:provider), instance_id: @route.fetch(:instance))
    coordinator = inventory::ProbeCoordinator.new(instance_key: @key, enqueue: ->(**) { true })
    @token = inventory::Registry.claim_instance(instance_key: @key, callable: @callable, probe_request_handle: coordinator)
    probe = inventory::Registry.readiness_probe_started(instance_key: @key, publisher_token: @token)
    inventory::Registry.activate_instance_snapshot(
      publisher_token: @token, instance_key: @key, offerings: [offering], sequence: 0, probe_token: probe
    )
  end

  def offering
    inventory::OfferingDraft.new(
      provider_native_key: @route.fetch(:model), model: @route.fetch(:model), tier: :local,
      operation_evidence: operations,
      capability_evidence: {
        structured_output: inventory::CapabilityEvidence.new(capability: :structured_output, status: :supported, source: :provider_implementation)
      },
      context_evidence: known(131_072), max_output_evidence: known(@limit),
      embedding_dimensions_evidence: unknown, model_revision_evidence: unknown, tokenizer_evidence: unknown,
      quota_domains: {}, metadata: {}, publication_source: :provider_catalog,
      weight_inputs: { tier: 100, provider: 100, instance: 100, model_or_offering: 100 }, base_weight: 100_000_000
    )
  end

  def operations
    Legion::Extensions::Llm::Taxonomies::OPERATIONS.to_h do |operation|
      status, source = operation == :chat ? %i[supported provider_implementation] : %i[unknown absent]
      [operation, inventory::OperationEvidence.new(operation: operation, status: status, source: source)]
    end
  end

  def known(value) = inventory::ValueEvidence.new(status: :known, value: value, source: :provider_catalog)
  def unknown = inventory::ValueEvidence.new(status: :unknown, source: :absent)
end
