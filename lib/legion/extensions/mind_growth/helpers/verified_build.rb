# frozen_string_literal: true

require 'digest/sha2'
require 'pathname'
require 'tempfile'
require 'fileutils'
require 'legion/json/helper'
require 'legion/logging'
require 'legion/extensions/mind_growth/helpers/build_project_review'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Review all candidate files before publishing any implementation.
        class VerifiedBuild
          include Legion::Logging::Helper
          extend Legion::JSON::Helper

          IGNORED = %w[.git .bundle .rspec_status .rubocop_cache .DS_Store tmp coverage].freeze
          CHECKSUM = /\A[a-f0-9]{64}\z/

          def initialize(proposal:, path:, implementation: nil)
            @proposal = proposal
            @path = path
            @selection = implementation
          end

          # Input identity only; this does not assert approval or execution.
          def self.inventory(path:)
            raise ArgumentError, 'noncanonical project' unless File.realpath(path) == path

            Dir.glob('**/*', File::FNM_DOTMATCH, base: path).sort.each_with_object({}) do |relative, result|
              parts = relative.split('/')
              next if parts.any? { |part| IGNORED.include?(part) || %w[. ..].include?(part) }
              raise ArgumentError, 'private environment input' if parts.any? { |part| part == '.env' || part.start_with?('.env.') }

              file = File.join(path, relative)
              stat = File.lstat(file)
              raise ArgumentError, 'symlinked project input' if stat.symlink?
              next if stat.directory?
              raise ArgumentError, 'nonregular project input' unless stat.file? && stat.nlink == 1

              result[relative] = Digest::SHA256.file(file).hexdigest
            end
          end

          def self.project_digest(files:)
            Digest::SHA256.hexdigest(json_dump(files.sort.to_h))
          end

          def scaffold
            if @selection
              return failure(:invalid_operator_implementation) unless operator_selection?

              return { success: true, stage: :scaffold, source: :operator_supplied, path: @path, files: 0,
                       project_sha256: self.class.project_digest(files: @selection[:files_sha256]) }
            end
            return failure(:operator_implementation_required) if File.exist?(@path) && (!File.directory?(@path) || !Dir.empty?(@path))

            yield
          rescue ArgumentError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :verified_build)
            failure(:invalid_project, e.message)
          end

          def current?
            @published_inputs && self.class.inventory(path: @path) == @published_inputs
          rescue ArgumentError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :check_verified_build)
            false
          end

          def implement(targets:, current:, &)
            return failure(:stale_workspace) unless current.call
            return failure(:no_targets) if targets.empty?

            original_inputs = self.class.inventory(path: @path)
            return failure(:invalid_operator_implementation) if @selection && !operator_selection?

            preparation = prepare_project
            return preparation unless preparation[:success]

            @inputs = self.class.inventory(path: @path)
            return failure(:stale_project_preparation) unless prepared_inputs?(before: original_inputs, preparation: preparation)

            @originals = target_sources(targets: targets)
            return failure(:invalid_implementation_target) unless @originals

            candidates = collect_candidates(current: current, &)
            return candidates unless candidates[:success]

            @candidates = candidates[:sources]
            review = Legion::Extensions::MindGrowth::Helpers::BuildProjectReview.new(proposal: @proposal, path: @path).call(sources: @candidates)
            return failure(:project_review_failed).merge(review: review) unless approved_review?(review: review)
            return failure(:stale_project) unless current.call && unchanged?

            publish(current: current)
            { success: true, stage: :implement, files_implemented: @candidates.size, total_files: targets.size,
              path: @path, source: @selection ? :operator_supplied : :generated,
              before_project_sha256: self.class.project_digest(files: @inputs),
              files_sha256: candidate_digests, preparation: preparation, review: review }
          rescue ArgumentError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :verified_build)
            restore_published
            failure(:verified_implementation_failed, e.message)
          end

          private

          def operator_selection?
            return false unless @proposal.manual_decision == :approved
            return false unless @selection.is_a?(Hash) && @selection.keys.sort == %i[files_sha256 mode project_sha256 proposal_id]
            return false unless @selection[:mode] == 'operator_supplied' && @selection[:proposal_id] == @proposal.id

            files = @selection[:files_sha256]
            return false unless files.is_a?(Hash) && !files.empty?

            normalized = files.transform_keys(&:to_s)
            return false unless normalized.size == files.size
            return false unless normalized.all? { |name, checksum| safe_relative?(name) && checksum.is_a?(String) && CHECKSUM.match?(checksum) }

            @selection = @selection.merge(files_sha256: normalized)
            normalized == self.class.inventory(path: @path) &&
              @selection[:project_sha256] == self.class.project_digest(files: normalized)
          end

          def safe_relative?(name)
            name.is_a?(String) && !name.empty? && !name.include?("\0") && !Pathname.new(name).absolute? &&
              !name.split('/').intersect?(%w[. ..])
          end

          def prepare_project
            api = defined?(Legion::Extensions::Exec::Runners::Bundler) && Legion::Extensions::Exec::Runners::Bundler
            return failure(:project_preparation_unavailable) unless api.respond_to?(:prepare_project)

            result = api.prepare_project(path: @path)
            result[:success] == true ? result : failure(:project_preparation_failed).merge(preparation: result)
          end

          def prepared_inputs?(before:, preparation:)
            return false unless preparation[:gemfile_sha256] == before['Gemfile']
            return false unless preparation[:lock_sha256] == @inputs['Gemfile.lock']

            if before.key?('Gemfile.lock')
              preparation[:created_lock] == false && @inputs == before
            else
              preparation[:created_lock] == true && @inputs == before.merge('Gemfile.lock' => preparation[:lock_sha256])
            end
          end

          def target_sources(targets:)
            return unless targets.uniq.size == targets.size

            targets.each_with_object({}) do |file, result|
              relative = file.delete_prefix("#{@path}/")
              return nil unless file.start_with?("#{@path}/lib/") && safe_relative?(relative) && @inputs.key?(relative)

              result[file] = File.binread(file)
            end
          end

          def collect_candidates(current:)
            sources = {}
            @originals.each do |file, original|
              return failure(:stale_workspace) unless current.call && unchanged?

              result = @selection ? { success: true, code: original } : yield(file)
              return failure(:stale_workspace) unless current.call && unchanged?

              return failure(:implementation_failed).merge(implementation: result.except(:code)) unless result[:success] == true
              return failure(:invalid_implementation) unless result[:code].is_a?(String) && !result[:code].strip.empty?

              sources[file] = result[:code].dup.freeze
            end
            { success: true, sources: sources }
          end

          def approved_review?(review:)
            return false unless review.is_a?(Hash) && review[:success] == true && review[:verdict].to_s == 'approve'
            return false unless review.dig(:verification, :success) == true

            review_sources?(review: review) && review_inputs?(review: review)
          end

          def review_sources?(review:)
            files = review[:files_sha256]
            return false unless files.is_a?(Hash)

            normalized = files.transform_keys { |name| name.to_s.delete_prefix("#{@path}/") }
            normalized.size == files.size && normalized == candidate_digests
          end

          def review_inputs?(review:)
            pins = review[:input_pins]
            return false unless pins.is_a?(Hash) && pins.transform_keys(&:to_s).size == pins.size && pins.transform_keys(&:to_s) == @inputs
            return false unless review[:project_sha256] == self.class.project_digest(files: @inputs.merge(candidate_digests))

            specs = @inputs.select do |name, _|
              name.start_with?('spec/') || %w[.rspec .rubocop.yml Gemfile Gemfile.lock].include?(name)
            end
            review[:spec_sha256] == self.class.project_digest(files: specs)
          end

          def candidate_digests
            @candidates.to_h { |file, bytes| [file.delete_prefix("#{@path}/"), Digest::SHA256.hexdigest(bytes)] }
          end

          def unchanged? = self.class.inventory(path: @path) == @inputs

          def publish(current:)
            @published = {}
            @candidates.each do |file, bytes|
              raise IOError, 'build permission changed' unless current.call
              raise IOError, 'project input changed' unless self.class.inventory(path: @path) == expected_inputs
              next if bytes == @originals.fetch(file)

              publish_file(file: file, bytes: bytes, current: current)
              @published[file] = bytes
            end
            @published_inputs = expected_inputs
          end

          def publish_file(file:, bytes:, current:)
            scratch = File.join(@path, 'tmp')
            raise IOError, 'invalid project scratch directory' if File.symlink?(scratch)

            FileUtils.mkdir_p(scratch)
            raise IOError, 'noncanonical scratch directory' unless File.realpath(scratch) == scratch

            Tempfile.create('implementation-', scratch, binmode: true) do |output|
              output.write(bytes)
              output.flush
              output.fsync
              File.chmod(File.stat(file).mode & 0o777, output.path)
              raise IOError, 'build inputs changed before publication' unless current.call && self.class.inventory(path: @path) == expected_inputs

              File.rename(output.path, file)
            end
          end

          def expected_inputs
            @inputs.merge((@published || {}).to_h do |file, bytes|
              [file.delete_prefix("#{@path}/"), Digest::SHA256.hexdigest(bytes)]
            end)
          end

          def restore_published
            (@published || {}).each do |file, bytes|
              next unless File.file?(file) && !File.symlink?(file) && File.binread(file) == bytes

              File.binwrite(file, @originals.fetch(file))
            end
          end

          def failure(reason, error = nil)
            { success: false, stage: :implement, reason: reason, error: error || reason, retryable: false, path: @path,
unavailable: reason == :stale_workspace }
          end
        end
      end
    end
  end
end
