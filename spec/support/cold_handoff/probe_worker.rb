# frozen_string_literal: true

# Cold baseline-observation worker for the cold handoff fixture. It performs
# the same native discovery load as a real SuccessorWorker child (the current
# durable selection is bound before Canary is included), then exercises the
# already loaded implementation through the real SuccessorProbe. It writes no
# selection, dispatches no model, and never reselects.
require 'bundler/setup' if ENV['BUNDLE_GEMFILE'] && $PROGRAM_NAME == __FILE__
require 'socket'
require 'legion/extensions/mind_growth/helpers/successor_worker'
module Legion
  module Extensions
    module MindGrowth
      module Helpers
        class ColdHandoffProbeWorker
          def self.run(socket:, **)
            channel = SuccessorWorker::Channel.new(socket: socket)
            request = channel.start
            result = with_probe(request: request)
            symbols = result.keys.select { |key| result[key].is_a?(Symbol) }
            channel.write(result: result, symbols: symbols, pid: ::Process.pid)
          rescue StandardError => e
            channel.write(error: e.class.name, message: e.message, backtrace: e.backtrace&.first(8))
            raise
          ensure
            socket.close
          end

          def self.with_probe(request:)
            profile = request.fetch(:profile)
            Legion::Settings.with_overlay(profile) do
              Legion::Settings.with_overlay(extensions: { mind_growth: {} }) do
                require 'legion/extensions/mind_growth'
              end
              require 'legion/extensions/mind_growth/helpers/successor_probe'
              loaded = LocalAdoption.loaded
              probe = SuccessorProbe.new(root: request.fetch(:root)).call(loaded: loaded, job: request.fetch(:job),
                                                                            parent: request.fetch(:parent))
              { success: probe[:success] == true, probe: probe, receipt: loaded }
            end
          end
        end
      end
    end
  end
end

Legion::Extensions::MindGrowth::Helpers::ColdHandoffProbeWorker.run(socket: UNIXSocket.for_fd(3)) if $PROGRAM_NAME == __FILE__
