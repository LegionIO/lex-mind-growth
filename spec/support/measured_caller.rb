# frozen_string_literal: true

require 'digest/sha2'
require 'legion/logging'
require 'legion/extensions/mind_growth'
require 'legion/extensions/codegen'
require 'legion/extensions/eval'
require 'rspec/mocks/standalone'

# Only this trusted counter is invoked to collect the independent observations.
# The caller, declaration list and any edits remain strings throughout.
class ExampleTextCounter
  def bytes(text) = text.bytesize
  def letters(text) = text.length
  def segments(text) = text.grapheme_clusters.size
  def words(text) = text.split.size
  def lines(text) = text.lines.size
end

module MeasuredCaller
  module_function

  CALLER = "def width(counter, text)\n  counter.bytes(text)\nend\n"
  PUBLIC_NAMES = %i[bytes letters lines segments words].freeze
  DECLARATIONS = "class ExampleTextCounter\n#{PUBLIC_NAMES.map { |name| "  def #{name}(text); end\n" }.join}end\n".freeze
  SOURCES = { 'width.rb' => CALLER, 'counter.rb' => DECLARATIONS }.freeze

  def sha(text)
    Digest::SHA256.hexdigest(text)
  end

  def controls(samples:, expected:, **)
    readings = PUBLIC_NAMES.to_h do |name|
      method = ExampleTextCounter.public_instance_method(name)
      [name, samples.transform_values { |text| method.bind_call(ExampleTextCounter.new, text) }]
    end
    { probe_sha256: sha(Legion::JSON.dump(samples)), expected: expected, readings: readings }
  end

  def approval(**)
    manifest = SOURCES.map { |path, text| { path: path, sha256: sha(text) } }
    { repository: 'test/counter', source: 'operator', base_revision: 'a' * 40, files: manifest,
      objective: 'Count each visible unit once even when it contains multiple code points.',
      comparison: 'measured_public_interface', location: { path: 'width.rb', line: 2 }, retain_checks: true }
  end

  def prepare(root:, **)
    scope = approval
    key = scope.values_at(:repository, :base_revision, :objective, :files) + [{ source: 'operator' }]
    primary = controls(samples: { regular: 'a b', combined: "e\u0301", wrapped: "a\nb" }, expected: { regular: 3, combined: 1, wrapped: 3 })
    held_out = controls(samples: { regular: 'ß X', combined: "e\u0301 o", wrapped: "a\nb\n" }, expected: { regular: 3, combined: 3, wrapped: 4 })
    document = {
      case_id: sha(Legion::JSON.dump(key)), receiver: 'counter', implementation_sha256: Digest::SHA256.file(__FILE__).hexdigest,
      reference_sha256: sha(CALLER.sub('.bytes(', '.segments(')), primary: primary, held_out: held_out
    }
    bytes = Legion::JSON.dump(document)
    methods = primary[:readings].transform_keys { |name| ExampleTextCounter.public_instance_method(name) }
    evidence = Legion::Extensions::Eval::Helpers::InterfaceEvidence.new(caller_sha256: sha(CALLER), declarations: DECLARATIONS,
                                                                        probe_sha256: primary[:probe_sha256], readings: methods)
    scope.merge!(member_choices: evidence.member_choices, member_projection: sha(Legion::JSON.dump(evidence.member_choices)),
                 feedback_id: evidence.id, assessment_sha256: sha(bytes))
    Dir.mkdir(File.join(root, 'source'))
    SOURCES.each { |path, text| File.write(File.join(root, 'source', path), text) }
    File.open(File.join(root, "control-#{sha(bytes)}.json"), 'wx', 0o400) { |file| file.write(bytes) }
    { enabled: true, autonomous_build: true, base_path: root, canary: scope,
      canary_limits: { max_revisions: 1, max_recovery_attempts: 0 } }
  end
end

# Run each handoff in a fresh isolated Ruby process. Only the model boundary
# is scripted. Eval and Codegen use the actual installed clients.
profile_path, mode, member = ARGV
settings = if %w[prepare probe].include?(mode)
             profile = MeasuredCaller.prepare(root: File.join(File.dirname(profile_path), 'case'))
             File.write(profile_path, Legion::JSON.dump(profile))
             profile
           else
             Legion::JSON.load(File.read(profile_path))
           end
requests = []
allow(Legion::LLM).to receive(:started?).and_return(true)
allow(Legion::LLM).to receive(:chat) do |message:, schema:, **options|
  raise 'unexpected inference' unless member && requests.empty?
  raise 'routing override' if options.keys.intersect?(%i[provider model])
  raise 'tool override' if options.keys.intersect?(%i[tools tool_choice max_tokens])

  choices = schema.dig(:schema, :properties, :edits, :items, :properties, :member, :enum)
  requests << { prompt: Legion::JSON.load(message), choices: choices }
  { valid: true, data: { edits: [{ member: member }] }, metadata: { stop: { reason: :end_turn } } }
end

client = Legion::Extensions::MindGrowth::Client.new
result = Legion::Settings.with_overlay(extensions: { mind_growth: settings }) do
  mode == 'prepare' ? client.growth_status : client.run_growth_cycle
end
File.write("#{profile_path}.result", Legion::JSON.dump({ state: result[:canary], status: result[:status], requests: requests }))
