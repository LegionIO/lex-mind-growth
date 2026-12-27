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
        # Sealed vectors are written to a private root, never the package.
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

          def self.verify_digests(root:)
            root = File.realpath(root)
            manifest = json_load(File.binread(File.join(root, 'manifest.json')))
            errors = []
            [manifest[:context], manifest[:feedback]].compact.each do |section|
              check_section_pins(section: section, root: root, errors: errors)
            end
            Array(manifest[:cases]).each do |row|
              check_section_pins(section: row, root: File.join(root, 'transfer'), errors: errors, prefix: 'transfer/')
            end
            { success: errors.empty?, errors: errors, manifest: manifest }
          end

          def self.check_section_pins(section:, root:, errors:, prefix: '')
            section.each_value do |pin|
              next unless pin.is_a?(Hash) && pin.key?(:path) && pin.key?(:sha256) && pin[:path].is_a?(String)

              path = File.join(root, pin[:path])
              next unless File.file?(path)

              actual = Digest::SHA256.hexdigest(File.binread(path))
              errors << "#{prefix}#{pin[:path]}: expected #{pin[:sha256]}, got #{actual}" unless actual == pin[:sha256]
            end
          end
          private_class_method :check_section_pins
        end
      end
    end
  end
end
