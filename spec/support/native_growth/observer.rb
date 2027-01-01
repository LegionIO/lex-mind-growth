# frozen_string_literal: true

# Passive instrumentation in the stock daemon. It never invokes a runner,
# supplies a result, changes settings, or requests a model.
require 'digest'
require 'time'

TracePoint.new(:return) do |event|
  owner = event.defined_class.to_s
  method = event.method_id.to_s
  target = (owner == 'Legion::Extensions::MindGrowth::Helpers::CandidateVerification' && method == 'verify') ||
           (owner == 'Legion::Extensions::Eval::Runners::CodeReview' && method == 'evaluate_behavior')
  model = defined?(Legion::LLM) && event.self.equal?(Legion::LLM) && method == 'chat'
  ready = owner == '#<Class:Legion::Events>' && method == 'emit' &&
          event.binding.local_variable_get(:event_name) == 'service.ready'
  next unless target || model || ready

  row = { event: model ? 'unexpected_model_call' : 'return', owner: owner, method: method,
          observed_at: Time.now.utc.iso8601(6), pid: Process.pid,
          source_path: event.path, source_sha256: Digest::SHA256.file(event.path).hexdigest }
  if ready
    row[:startup] = { ready: Legion::Settings[:client][:ready], role: Legion::ProcessRole.current,
                     client_name: Legion::Settings[:client][:name],
                     api_ready: Legion::Readiness.status[:api] == true, host_version: Legion::VERSION,
                      settings_files: Legion::Settings.get.loaded_files,
                      growth_path: Gem.loaded_specs.fetch('lex-mind-growth').full_gem_path,
                      api: Legion::Settings[:api].slice(:bind, :port) }
  elsif target
    row[:result] = event.return_value
    if method == 'verify' && row[:result].is_a?(Hash) && row[:result][:evaluation_id]
      base = Legion::Settings[:extensions][:mind_growth][:base_path]
      record = File.join(base, "evaluation-record-#{row[:result][:evaluation_id]}.json")
      row[:record_sha256] = Digest::SHA256.file(record).hexdigest if File.file?(record)
    end
    row[:arguments] = %i[code spec_code].to_h { |name| [name, event.binding.local_variable_get(name)] } if method == 'evaluate_behavior'
    row[:callers] = caller_locations(0, 80).map { |location| { path: location.path, label: location.label } }
  end
  line = "#{Legion::JSON.dump(row)}\n"
  if line.bytesize > 65_536
    row = row.slice(:owner, :method, :observed_at, :pid, :source_path, :source_sha256)
             .merge(event: 'observation_error', bytes: line.bytesize, sha256: Digest::SHA256.hexdigest(line))
    line = "#{Legion::JSON.dump(row)}\n"
  end
  File.open(ENV.fetch('LEGION_NATIVE_TRACE'), File::WRONLY | File::APPEND | File::CREAT, 0o600) do |file|
    file.syswrite(line)
  end
end.enable
