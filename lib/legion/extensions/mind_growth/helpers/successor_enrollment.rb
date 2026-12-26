# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/extensions/mind_growth/helpers/approved_source_set'
require 'legion/extensions/mind_growth/helpers/candidate_repair_scope'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Startup policy, not a grade. Never load either target before the cold
        # selector has authenticated the worker's complete implementation.
        class SuccessorEnrollment
          include Legion::JSON::Helper
          include Legion::Logging::Helper

          ROOT = File.realpath('../../../../..', __dir__)
          CONTROLS = File.join(ROOT, 'spec/support/growth_controls')
          FEATURE_SET = 'mind_growth_context_v1'
          MAX_OUTPUT_TOKENS = 65_536
          STATEMENTS = { context: [110].freeze, feedback: [201, 202].freeze }.freeze
          INPUTS = { scope: :scope_file, spec: :spec_file, prelude: :prelude_file, suite: :mapping_file }.freeze
          CASE_FILES = %i[spec_file prelude_file mapping_file control_file source_file scope_file sealed_data_file].freeze
          IDENTIFIER = /\A[a-zA-Z0-9][\w.-]{0,127}\z/

          # The mandatory independent review must use the same pinned local
          # route and per-request output limit as generation.
          def self.review_pinned?(validation:, route:, limit:)
            return false unless validation in { run_specs: true, llm_review: true, review_k: 1, review_models: [Hash => reviewer] }
            return false unless route in { provider: 'vllm', instance: String, model: String, **nil }

            reviewer == route.merge(maximum_attempts: 1, max_tokens: limit) && limit.is_a?(Integer) && limit.positive?
          end

          def self.review_observed?(review:, route:, limit:)
            return false unless review in { passed: true, recommendation: 'approve', metadata: Hash => metadata }
            return false unless metadata in { request_id: String => request, routing: Hash => actual, stop: { reason: reason },
                                             output_limit: { requested_max_tokens: ^limit, effective_max_tokens: Integer => effective },
                                             tokens: { output: Integer => output } }

            !request.empty? && %w[end_turn stop_sequence stop].include?(reason.to_s) && effective.between?(1, limit) &&
              output.between?(1, effective) && route.all? { |key, value| actual[key].to_s == value }
          end

          def build(configured:, defaults:, **)
            @enrollment = configured.dig(:local_verification, :enrollment)
            return defaults unless @enrollment.is_a?(Hash) && configured[:enabled] != false &&
                                   configured.dig(:local_verification, :enabled) != false

            validate_configuration!(configured: configured)
            @features = ApprovedSourceSet.features(feature_set: FEATURE_SET)
            manifest = json_load(File.read(File.join(CONTROLS, 'manifest.json')))
            @repair = defaults.dig(:local_verification, :repair).merge(enabled: true, **@enrollment.fetch(:route))
            @repair.merge!(configured.dig(:local_verification, :repair) || {})
            context = target(role: :context, control: manifest.fetch(:context))
            feedback = target(role: :feedback, control: manifest.fetch(:feedback))
            feedback[:cases] = sealed_cases(rows: manifest.fetch(:cases))
            verify_dependencies!(request: context[:request], feedback: feedback)
            enrolled_settings(defaults: defaults, configured: configured, context: context, feedback: feedback)
          rescue KeyError => e
            raise ArgumentError, "invalid successor enrollment controls: #{e.message}"
          end

          private

          def validate_configuration!(configured:)
            route = @enrollment[:route]
            unless (route in { provider: 'vllm', instance: String, model: String, **nil }) && route.values.none? { |value| value.strip.empty? }
              raise ArgumentError, 'enrollment requires a pinned local vllm instance and model'
            end
            raise ArgumentError, 'invalid enrollment trial_id' unless @enrollment[:trial_id].is_a?(String) && IDENTIFIER.match?(@enrollment[:trial_id])

            worker = configured.dig(:local_adoption, :worker_id)
            raise ArgumentError, 'invalid enrollment worker_id' unless worker.is_a?(String) && IDENTIFIER.match?(worker)
            raise ArgumentError, 'enrollment requires a private base_path' unless configured[:base_path].is_a?(String) && !configured[:base_path].strip.empty?

            verification = configured.fetch(:local_verification)
            if configured[:canary] || verification[:request] || verification.key?(:successor) || @enrollment.key?(:job) ||
               (verification.fetch(:repair, {}).keys - %i[enabled seed temperature top_p]).any?
              raise ArgumentError, 'enrollment cannot override pinned verification inputs'
            end

            validate_limits!(limits: configured.fetch(:canary_limits, {}))
          end

          def validate_limits!(limits:)
            tokens = limits.fetch(:output_tokens, MAX_OUTPUT_TOKENS)
            raise ArgumentError, 'invalid enrollment output_tokens' unless tokens.is_a?(Integer) && tokens.positive?
            raise ArgumentError, 'enrollment requires one revision' unless limits.fetch(:max_revisions, 1).eql?(1)
          end

          def enrolled_settings(defaults:, configured:, context:, feedback:)
            scopes = { context: context[:request][:scope_sha256], feedback: feedback[:request][:scope_sha256] }
            adoption = defaults[:local_adoption].merge(enabled: configured[:local_adoption].fetch(:enabled, true), mode: 'verified_scope',
                                                       feature_set: FEATURE_SET, source_scopes: scopes, worker_id: configured.dig(:local_adoption, :worker_id))
            # The native overlay merges hashes and unions arrays. Keep both
            # jobs out of the active slots so switching jobs cannot union them.
            action = configured[:local_verification].fetch(:input_action, 'dispatch')
            job = { canary: context[:canary], local_verification: context.slice(:request, :repair).merge(enabled: true, input_action: action) }
            verification = defaults[:local_verification].merge(enabled: true, repair: @repair, enrollment: @enrollment.merge(job: job), successor: feedback)
            limits = configured.fetch(:canary_limits, {})
            defaults.merge(enabled: true, autonomous_build: configured.fetch(:autonomous_build, true), base_path: configured[:base_path],
                           local_adoption: adoption, local_verification: verification,
                           canary_limits: defaults[:canary_limits].merge(max_revisions: 1, max_recovery_attempts: 0,
                                                                         output_tokens: limits.fetch(:output_tokens, MAX_OUTPUT_TOKENS)))
          end

          def target(role:, control:)
            feature = @features.fetch(role.to_s)
            request = baseline_request(role: role, control: control, path: feature[:path])
            canary = json_load(File.read(request[:scope_path]))
            source = File.read(File.join(ROOT, feature[:path]))
            validate_target!(role: role, request: request, canary: canary, source: source, control: control)
            scope = repair_scope(feature: feature, role: role, source: source, task: canary[:objective])
            points = CandidateRepairScope.new.descriptors(sources: { feature[:path] => source }, scope: scope)
            raise ArgumentError, "invalid #{role} statement bounds" unless points

            region = points.first.fetch(:region)
            span = region.slice(:first_line, :last_line)
            permission = control.fetch(:structural_symbol_keys, true)
            raise ArgumentError, 'invalid structural symbol grant' unless [true, false].include?(permission)

            scope[:local_context] = { span: span, structural_symbol_keys: permission }
            if role == :context
              request[:task_context] = scope.slice(:path, :source_sha256).merge(selector: scope[:statements].first, span: span,
                                                                                excerpt_sha256: Digest::SHA256.hexdigest(region[:before]))
            end
            control_pin(file: control.fetch(:case_manifest_file)) if role == :feedback
            { canary: canary, request: request, repair: @repair.merge(scope: scope) }
          end

          def baseline_request(role:, control:, path:)
            request = { mode: 'baseline', source_layout: 'canonical', source_root: ROOT, path: path,
                        trial_id: @enrollment.fetch(:trial_id), run_id: role.to_s }
            inputs = INPUTS
            inputs = inputs.merge(verification_dependencies: :verification_dependencies_file) if role == :context
            inputs.each do |name, key|
              pin = control_pin(file: control.fetch(key))
              request[:"#{name}_path"] = pin[:path]
              request[:"#{name}_sha256"] = pin[:sha256]
            end
            request
          end

          def validate_target!(role:, request:, canary:, source:, control:)
            sha = Digest::SHA256.hexdigest(source)
            unless (canary in { source: 'operator', repository: 'LegionIO/lex-mind-growth', base_revision: /\A[a-f0-9]{40}\z/, objective: String }) &&
                   !canary[:objective].strip.empty? && canary[:files] == [{ path: request[:path], sha256: sha }] && !canary.key?(:asset)
              raise ArgumentError, "#{role} scope does not pin the active repository target"
            end
            if role == :feedback && canary[:comparison] != 'static_public_interface'
              raise ArgumentError, 'the feedback scope must retain the caller parameter projection'
            end

            mapping = json_load(File.read(request[:suite_path]))
            return if mapping.values_at(:source_sha256, :spec_sha256, :prelude_sha256) == [sha, request[:spec_sha256], request[:prelude_sha256]] &&
                      (!control.key?(:case_manifest_file) || mapping[:case_manifest_sha256] == control[:case_manifest_file][:sha256])

            raise ArgumentError, "#{role} mapping does not match the frozen inputs"
          end

          def repair_scope(feature:, role:, source:, task:)
            lines = source.lines
            statements = STATEMENTS.fetch(role).map do |line|
              { method: feature[:method], line: line, sha256: Digest::SHA256.hexdigest(lines.fetch(line - 1).strip) }
            end
            { path: feature[:path], source_sha256: Digest::SHA256.hexdigest(source), statements: statements, task: task }
          end

          def verify_dependencies!(request:, feedback:)
            dependency = json_load(File.read(request[:verification_dependencies_path]))
            target = feedback.fetch(:canary).fetch(:files).first
            return if dependency == { schema_version: 1, readonly_sources: [target.merge(source: File.read(File.join(ROOT, target[:path])))] }

            raise ArgumentError, 'context dependency does not match baseline feedback'
          end

          def sealed_cases(rows:)
            raise ArgumentError, 'missing sealed cases' unless rows.is_a?(Array) && !rows.empty?

            ids = rows.map { |row| row.fetch(:case_id) }
            raise ArgumentError, 'invalid case identity' unless ids.uniq == ids && ids.all? { |id| id.is_a?(String) && IDENTIFIER.match?(id) }

            rows.map do |row|
              files = CASE_FILES.to_h do |key|
                file = row.fetch(key)
                private_path = nil
                if key == :sealed_data_file && file[:path].nil?
                  root = @enrollment[:transfer_data_root]
                  private_path = root.is_a?(Hash) ? root.fetch(row[:case_id]) : File.join(root.to_s, "#{row[:case_id]}.json")
                  file = file.merge(path: private_path)
                end
                [key, control_pin(file: file, private_path: private_path)]
              end
              row.slice(:case_id, :method, :owner, :source_path).merge(files)
            end
          end

          def control_pin(file:, private_path: nil)
            raise ArgumentError, 'invalid enrollment control' unless file.is_a?(Hash) && file[:sha256].is_a?(String)

            configured_path = private_path || (File.expand_path(file[:path], CONTROLS) if file[:path].is_a?(String))
            raise ArgumentError, 'missing private enrollment control path' unless configured_path.is_a?(String)

            path = File.realpath(configured_path)
            allowed = private_path || path.start_with?("#{CONTROLS}/")
            unless allowed && File.file?(path) && Digest::SHA256.file(path).hexdigest == file[:sha256]
              raise ArgumentError, "invalid enrollment control #{file[:path]}"
            end

            file.merge(path: path)
          end
        end
      end
    end
  end
end
