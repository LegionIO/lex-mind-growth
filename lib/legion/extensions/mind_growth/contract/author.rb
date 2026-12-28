# frozen_string_literal: true

require 'digest/sha2'
require 'fileutils'
require 'legion/json/helper'

module Legion
  module Extensions
    module MindGrowth
      module Contract
        # Builds a frozen A/B/C control package for one registered weakness.
        # Proposers cannot author, alter or select their grading controls.
        # Sealed vectors and controls are withheld from the proposer projection.
        class Author
          include Legion::JSON::Helper
          extend Legion::JSON::Helper

          SCHEMA_VERSION = 2

          class Incomplete < StandardError; end

          # Same formula as GrowthScheduler — deterministic identity per target.
          def self.weakness_id(owner:, method:, repository: '')
            Digest::SHA256.hexdigest(json_generate(['operation', owner, method, repository]))[0, 16]
          end

          # Proposer sees only the task, never the grading or sealed material.
          def self.proposer_projection(manifest:)
            w = manifest.fetch(:weakness)
            { trial_id:         manifest.fetch(:trial_id),
              weakness:         w.slice(:id, :label, :objective, :owner, :method, :path).merge(observed: w.dig(:evidence, :observed)),
              input_comparison: manifest.fetch(:input_comparison),
              route:            manifest.fetch(:route),
              limits:           manifest.fetch(:limits),
              a_check_ids:      manifest.dig(:context, :checks),
              proposer_policy:  manifest.fetch(:proposer_policy) }
          end

          # Only these original external sealed vectors predate in-package
          # custody. A new package cannot opt into the historical nil-path rule.
          EXTERNAL_SEALED = {
            'c07' => '2c72195d2b62e13e858eb2d1971de2a435f2cb41afef2e7c742e7f75bcf7ac74',
            'c19' => '788fe85dc64abf50c4ad1d03b04c13637b8f2a16029ef76638058999767e7a85',
            'c31' => '3856626a2569fa7d0a7928141a1489d00f8fffd97401afd7bf91f752e9b5eabd',
            'c45' => 'bc817f9df9812c01579dc9c92b8914251d1ab3b1fafd489e3794b3363d9bbe76',
            'c52' => '239701dd6e6ff8a62661fbe97603480d4d337391757122815e54dbbffecabbdd',
            'c68' => 'f68b2d57730a0c990039b0f5427928d93ee8b6b86c0db37b4a7752e2f70243f0'
          }.freeze

          def self.seal_manifest(root:)
            root = File.realpath(root)
            manifest_path = package_file(root: root, path: 'manifest.json')
            manifest = json_load(File.binread(manifest_path))
            each_package_pin(manifest: manifest) do |pin, location|
              next if external_sealed?(manifest: manifest, pin: pin, location: location)

              path = package_file(root: root, path: pin[:path])
              pin[:sha256] = Digest::SHA256.file(path).hexdigest
            end
            File.binwrite(manifest_path, "#{json_dump(manifest)}\n")
            manifest
          end

          def self.verify_digests(root:)
            root = File.realpath(root)
            manifest = json_load(File.binread(package_file(root: root, path: 'manifest.json')))
            errors = []
            each_package_pin(manifest: manifest) do |pin, location|
              next if external_sealed?(manifest: manifest, pin: pin, location: location)

              begin
                path = package_file(root: root, path: pin[:path])
                actual = Digest::SHA256.file(path).hexdigest
                errors << "#{location.join('.')}: digest mismatch" unless pin[:sha256] == actual
              rescue Incomplete => e
                errors << e.message
              end
            end
            { success: errors.empty?, errors: errors, manifest: manifest }
          end

          # Used for source and mapping references too: reject links at every
          # component, not merely a symlink at the final file.
          def self.package_file(root:, path:)
            unless path.is_a?(String) && !path.empty? && !path.include?("\0") && !path.include?('\\') &&
                   !path.start_with?('/') && !path.split('/', -1).intersect?(['', '.', '..'])
              raise Incomplete, "invalid pinned path #{path.inspect}"
            end

            current = root
            path.split('/').each do |part|
              current = File.join(current, part)
              raise Incomplete, "symlink pinned path #{path}" if File.symlink?(current)
            end
            raise Incomplete, "missing pinned file #{path}" unless File.file?(current)
            raise Incomplete, "escaped pinned path #{path}" unless File.realpath(current).start_with?("#{File.realpath(root)}/")

            current
          end

          def self.each_package_pin(manifest:, &)
            manifest.except(:weakness, :input_comparison).each do |key, value|
              walk_pins(value: value, location: [key], &)
            end
          end
          private_class_method :each_package_pin

          def self.walk_pins(value:, location:, &)
            case value
            when Hash
              if value.key?(:path) || value.key?(:sha256)
                yield value, location
              else
                value.each { |key, child| walk_pins(value: child, location: location + [key], &) }
              end
            when Array
              value.each_with_index { |child, index| walk_pins(value: child, location: location + [index], &) }
            end
          end
          private_class_method :walk_pins

          def self.external_sealed?(manifest:, pin:, location:)
            return false if manifest.key?(:preparation) || !pin[:path].nil? || location.size != 3 ||
                            location.first != :cases || location.last != :sealed_data_file

            historical = (manifest[:schema_version] == 1 && !manifest.key?(:trial_id)) ||
                         manifest[:trial_id] == 'growth-v2-709fbb0e391b39d4'
            case_id = manifest.fetch(:cases).fetch(location[1]).fetch(:case_id)
            historical && pin.key?(:path) && EXTERNAL_SEALED.key?(case_id) && EXTERNAL_SEALED[case_id] == pin[:sha256]
          end
          private_class_method :external_sealed?
        end
      end
    end
  end
end
