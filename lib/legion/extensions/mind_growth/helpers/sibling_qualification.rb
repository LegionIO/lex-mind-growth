# frozen_string_literal: true

require 'tmpdir'
require 'etc'
require 'digest/sha2'
require 'legion/json'
require 'legion/json/helper'
require 'legion/extensions/exec/helpers/isolated_ruby'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # The trusted qualification spec owns the expectations. Only source
        # bytes and public calls reach the separate, isolated candidate process.
        class SiblingQualification
          extend Legion::JSON::Helper

          ENTRY = File.expand_path('sibling_qualification_entry.rb', __dir__)
          ROLES = %w[context feedback].freeze

          def self.observe(role:, source:, inputs:)
            raise ArgumentError, 'unknown sibling qualification role' unless ROLES.include?(role)
            raise ArgumentError, 'missing public inputs' unless inputs.is_a?(Array) && inputs.any? && inputs.all?(Hash)

            sha = Digest::SHA256.hexdigest(source)
            result = Dir.mktmpdir('sibling-qualification-', Etc.systmpdir) do |directory|
              root = File.realpath(directory)
              path = File.join(root, 'candidate.rb')
              File.binwrite(path, source)
              File.chmod(0o400, path)
              entry = File.join(root, 'observe.rb')
              File.binwrite(entry, File.binread(ENTRY))
              execution = Legion::Extensions::Exec::Helpers::IsolatedRuby.new.launch(
                dir: root, entry: entry, input: json_generate({ role: role, inputs: inputs }),
                load_paths: [root, *%w[legion-json multi_json].flat_map { |name| Gem.loaded_specs.fetch(name).full_require_paths }],
                timeout: 15, output_bytes: 1_048_576, protected_paths: [File.realpath(Dir.pwd)]
              )
              raise IOError, 'sibling candidate source changed' unless Digest::SHA256.file(path).hexdigest == sha

              execution
            end
            unless result[:success] && result[:boundary] == :seatbelt && result[:pid].is_a?(Integer) && result[:pid] != ::Process.pid
              raise IOError, "sibling candidate execution unavailable: #{result[:reason]}"
            end

            rows = json_load(result.fetch(:output))
            raise IOError, 'invalid sibling candidate observations' unless valid_observations?(rows: rows, inputs: inputs)

            { outputs: rows.map { |row| row.fetch(:output) }, execution: result.except(:output).merge(source_sha256: sha) }
          end

          def self.valid_observations?(rows:, inputs:)
            rows.is_a?(Array) && rows.size == inputs.size && rows.all? { |row| row.is_a?(Hash) && row[:unchanged] == true }
          end
          private_class_method :valid_observations?
        end
      end
    end
  end
end
