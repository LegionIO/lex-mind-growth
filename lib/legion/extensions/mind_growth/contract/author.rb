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

          # Recompute every in-package pin from the actual files and rewrite
          # the manifest. Sealed references (path: nil) keep the privately
          # computed digest; only path-bearing pins are re-derived here.
          def self.seal_manifest(root:)
            root = File.realpath(root)
            manifest = json_load(File.binread(File.join(root, 'manifest.json')))
            [manifest[:context], manifest[:feedback]].compact.each do |section|
              seal_section_pins(section: section, root: root)
            end
            Array(manifest[:cases]).each do |row|
              seal_section_pins(section: row, root: root)
            end
            File.binwrite(File.join(root, 'manifest.json'), "#{json_dump(manifest)}\n")
            manifest
          end

          def self.verify_digests(root:)
            root = File.realpath(root)
            manifest = json_load(File.binread(File.join(root, 'manifest.json')))
            errors = []
            [manifest[:context], manifest[:feedback]].compact.each do |section|
              check_section_pins(section: section, root: root, errors: errors)
            end
            Array(manifest[:cases]).each do |row|
              check_section_pins(section: row, root: root, errors: errors)
            end
            { success: errors.empty?, errors: errors, manifest: manifest }
          end

          def self.seal_section_pins(section:, root:)
            section.each_value do |pin|
              next unless pin.is_a?(Hash) && pin.key?(:path) && pin[:path].is_a?(String)

              path = File.join(root, pin[:path])
              raise Incomplete, "missing sealable file #{pin[:path]}" unless File.file?(path)

              pin[:sha256] = Digest::SHA256.hexdigest(File.binread(path))
            end
          end
          private_class_method :seal_section_pins

          # Every path-bearing pin must exist and match its digest. A nil path
          # is the sealed-material convention (private transfer_data_root) and
          # is intentionally digest-only.
          def self.check_section_pins(section:, root:, errors:)
            section.each_value do |pin|
              next unless pin.is_a?(Hash) && pin.key?(:path) && pin.key?(:sha256)
              next if pin[:path].nil?

              unless pin[:path].is_a?(String)
                errors << "#{pin[:path].inspect}: invalid pin path"
                next
              end

              path = File.join(root, pin[:path])
              unless File.file?(path)
                errors << "#{pin[:path]}: missing pinned file"
                next
              end

              actual = Digest::SHA256.hexdigest(File.binread(path))
              errors << "#{pin[:path]}: expected #{pin[:sha256]}, got #{actual}" unless actual == pin[:sha256]
            end
          end
          private_class_method :check_section_pins
        end
      end
    end
  end
end
