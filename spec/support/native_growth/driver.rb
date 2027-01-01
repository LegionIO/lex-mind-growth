# frozen_string_literal: true

require 'bundler'
require 'fileutils'
require 'net/http'
require 'rbconfig'
require 'socket'
require 'tmpdir'
require_relative 'configuration'
require_relative 'contract'

module NativeGrowthIntegration
  # Owns one disposable stock daemon, never an existing user's process.
  class Driver
    SAFE_ENV = %w[PATH LANG LC_ALL GEM_HOME GEM_PATH BUNDLE_PATH BUNDLE_BIN_PATH BUNDLER_VERSION].freeze

    def initialize(host:, timeout: 180, **)
      @host = File.realpath(host)
      @growth = File.realpath(File.expand_path('../../..', __dir__))
      @timeout = timeout
      require_bundle
    end

    def run(**)
      root = File.realpath(Dir.mktmpdir('native-growth-'))
      @configuration = NativeGrowthIntegration::Configuration.new(root: root)
      @trace = File.join(root, 'trace.jsonl')
      @port = available_port
      launch
      rows, record = await_evaluation
      summary = NativeGrowthIntegration::Contract.new(configuration: @configuration, pid: @pid, growth_root: @growth)
                                                 .check(record: record, rows: rows)
      health(rows: rows)
      stop
      raise "Native host exited unsuccessfully; inspect #{root}" unless @status.success?

      FileUtils.remove_entry_secure(root)
      summary
    ensure
      stop if @pid && !@status
    end

    private

    def require_bundle
      actual_host = File.realpath(Gem.loaded_specs.fetch('legionio').full_gem_path)
      actual_growth = File.realpath(Gem.loaded_specs.fetch('lex-mind-growth').full_gem_path)
      return if actual_host == @host && actual_growth == @growth

      raise 'Use the supplied LegionIO host bundle with this Growth checkout; no dependencies are added by this test.'
    end

    def available_port
      TCPServer.open('127.0.0.1', 0) { |socket| socket.addr[1] }
    end

    def environment
      SAFE_ENV.filter_map { |key| [key, ENV[key]] if ENV.key?(key) }.to_h.merge(
        'HOME' => @configuration.path(name: 'home'), 'TMPDIR' => @configuration.path(name: 'tmp'),
        'BUNDLE_GEMFILE' => Bundler.default_gemfile.to_s, 'RUBYOPT' => '-rbundler/setup',
        'LEGION_SETTINGS_DIRS' => @configuration.path(name: 'settings'),
        'LEGION_LOADED_TEMPFILE_DIR' => @configuration.path(name: 'tmp'),
        'LEGION_DNS_BOOTSTRAP' => 'false', 'LEGION_MODE' => 'lite', 'LEGION_LOCAL' => 'true',
        'LEGION_NATIVE_TRACE' => @trace
      )
    end

    def launch
      executable = File.join(@host, 'exe', 'legionio')
      observer = File.join(__dir__, 'observer.rb')
      @pid = Process.spawn(environment, RbConfig.ruby, '-rbundler/setup', '-r', observer, executable, 'start',
                           "--pidfile=#{@configuration.path(name: 'daemon.pid')}", "--http-port=#{@port}",
                           '--log-level=debug', chdir: @host, unsetenv_others: true,
                           out: @configuration.path(name: 'console.log'), err: %i[child out])
    end

    def rows
      return [] unless File.file?(@trace)

      File.readlines(@trace).select { |line| line.end_with?("\n") }.map { |line| Legion::JSON.load(line) }
    end

    def await_evaluation
      (@timeout * 10).times do
        observed = rows
        records = Dir.glob(@configuration.path(name: 'workspace/evaluation-record-*.json'))
        replayed = observed.count { |row| row[:method] == 'verify' && row[:pid] == @pid } >= 2
        ready = observed.any? { |row| row[:startup] }
        latest = observed.reverse.find { |row| row[:method] == 'verify' && row[:pid] == @pid }
        if ready && latest && latest.dig(:result, :success) != true
          raise "Native job did not complete (#{latest.dig(:result, :reason)}); inspect #{@configuration.root}"
        end
        return [observed, Legion::JSON.load(File.read(records.first))] if replayed && ready && records.size == 1 && owned_pidfile?
        raise "Native host exited before evaluation; inspect #{@configuration.root}" if exited?

        sleep 0.1
      end
      raise "Native evaluation/replay timed out; inspect #{@configuration.root}"
    end

    def owned_pidfile?
      file = @configuration.path(name: 'daemon.pid')
      File.file?(file) && File.read(file).strip == @pid.to_s
    end

    def health(rows:)
      client = Net::HTTP.new('127.0.0.1', @port, nil)
      client.open_timeout = client.read_timeout = 3
      response = client.get('/api/health')
      File.write(@configuration.path(name: 'health.json'), response.body, mode: 'wx', perm: 0o600)
      body = Legion::JSON.load(response.body)
      expected = "native-growth-#{Process.pid}"
      startup = rows.find { |row| row[:startup] && row[:pid] == @pid }.fetch(:startup)
      owned = startup[:api_ready] && startup[:client_name] == expected &&
              startup[:api] == { bind: '127.0.0.1', port: @port }
      healthy = [200, 503].include?(response.code.to_i) && %w[ok degraded].include?(body.dig(:data, :status)) &&
                body.dig(:data, :version) == startup[:host_version]
      return if owned && healthy

      raise 'The native loopback API did not identify the owned worker.'
    end

    def exited?
      return true if @status

      pair = Process.waitpid2(@pid, Process::WNOHANG)
      @status = pair.last if pair
      !@status.nil?
    end

    def stop
      return if exited?

      Process.kill('INT', @pid)
      200.times do
        return if exited?

        sleep 0.1
      end
      Process.kill('TERM', @pid)
      @status = Process.waitpid2(@pid).last
    end
  end
end
