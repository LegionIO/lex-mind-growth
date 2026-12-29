# frozen_string_literal: true

require 'fileutils'
require 'securerandom'
require 'time'
require 'legion/extensions/mind_growth/helpers/successor_confirmation'

module Legion
  module Extensions
    module MindGrowth
      module SpecSupport
        # Synthetic upstream confirmation, never an earned score. Persist the
        # boundary so an ordinary exec'd worker can use the real read-only
        # authenticators; no Ruby singleton overrides cross the process boundary.
        class RetainedConfirmationFixture
          CODEC = Legion::Extensions::Eval::Helpers::ComparisonCodec
          STORE = Legion::Extensions::Eval::Helpers::ComparisonStore

          def self.build(root:, enrollment:, winner:, rule:)
            new(root: root, enrollment: enrollment, winner: winner, rule: rule).build
          end

          def initialize(root:, enrollment:, winner:, rule:)
            @root = root
            @enrollment = enrollment
            @winner = winner
            @rule = rule
          end

          def build
            prepare_package
            original = Legion::JSON.load(File.binread(File.join(@root, 'recursion-evidence.json')))
            original_private = STORE.new(root: File.join(@root, 'comparison-private'), bytes: 4_194_304)
            original_private.write(name: 'trial.json', payload: { parent: @winner.fetch(:parent) })
            original_private.write(name: 'comparison.json', payload: { references: original.fetch(:second_proposals) })
            reader = Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation.new(root: @root)
            materials = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.retention_materials(enrollment: @enrollment)
            evidence = reader.send(:load_evidence, parent: @winner.fetch(:parent))
            raise 'upstream confirmation fixture did not resolve its original implementations' unless evidence

            binding = reader.send(:confirmation_binding, parent: @winner.fetch(:parent), enrollment: @enrollment,
                                  materials: materials, evidence: evidence)
            persist_panel(reader: reader, materials: materials, evidence: evidence, binding: binding)
            panel = reader.read(parent: @winner.fetch(:parent), enrollment: @enrollment)
            raise "upstream confirmation fixture failed native replay: #{panel.inspect}" unless panel[:success]

            panel
          end

          private

          def prepare_package
            package = File.join(@root, 'confirmation-fixture')
            FileUtils.mkdir_p(package, mode: 0o700)
            rule_pin = pin(root: package, name: 'rule.json', bytes: Legion::JSON.dump(@rule))
            cases = @rule.fetch(:winner_confirmation).fetch(:additional_case_ids).map do |id|
              files = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment::CASE_FILES.to_h do |name|
                [name, pin(root: package, name: "#{id}-#{name}.json", bytes: Legion::JSON.dump({ fixture: id, material: name }))]
              end
              files.merge(case_id: id, method: 'feedback_input',
                          owner: 'Legion::Extensions::MindGrowth::Helpers::RevisionFeedback',
                          source_path: 'lib/legion/extensions/mind_growth/helpers/revision_feedback.rb')
            end
            manifest = { trial_id: @enrollment.fetch(:trial_id), feature_set: 'mind_growth_context_v1',
                         retention: { rule_file: rule_pin }, confirmation_cases: cases }
            manifest_pin = pin(root: package, name: 'manifest.json', bytes: Legion::JSON.dump(manifest))
            @enrollment[:package_root] = package
            @enrollment[:package_sha256] = manifest_pin.fetch(:sha256)
          end

          def persist_panel(reader:, materials:, evidence:, binding:)
            mapping = evidence[:implementations].keys.to_h { |id| [id, CODEC.digest(value: ['fixture-confirmation', id])[0, 32]] }
            aliases = reader.send(:build_alias_record, implementations: evidence[:implementations], arm_mapping: mapping).merge(binding: binding)
            ids = reader.send(:build_trial_ids, role_mapping: aliases[:role_mapping])
            parent = @winner.fetch(:parent)
            dummy_pins = { limits: { input_bytes: 131_072 } }
            source_sha = Digest::SHA256.hexdigest('fixture-source')
            reset_sha = Digest::SHA256.hexdigest('fixture-reset')
            enriched_cases = materials[:cases].map do |row|
              row.merge(raw_source_sha256: source_sha, reset_sha256: reset_sha,
                        common_pins: dummy_pins, prior_positive_check_ids: [],
                        baseline: { kind: 'comparison_baseline', id: Digest::SHA256.hexdigest(row[:case_id]),
                                    case_id: row[:case_id], parent: parent })
            end
            order = enriched_cases.each_with_index.flat_map do |row, index|
              mapping.values.sort.rotate(index).map { |arm| { arm_id: arm, case_id: row[:case_id] } }
            end
            trial = { binding: binding, comparison_id: SecureRandom.hex(16), nonce: SecureRandom.hex(32),
                      alias_record: aliases, arm_mapping: mapping, arm_aliases: aliases[:confirmation_to_original],
                      ids: ids, arms: mapping.values.sort, case_ids: enriched_cases.map { |row| row[:case_id] },
                      cases: enriched_cases, order: order,
                      original_evidence_plan_id: evidence[:plan_id] }
            private_store = STORE.new(root: File.join(@root, 'confirmation-private'), bytes: 4_194_304)
            private_store.write(name: 'trial.json', payload: trial)
            private_store.write(name: 'alias-mapping.json', payload: aliases)
            persist_result(reader: reader, evidence: evidence, trial: trial, private_store: private_store)
          end

          def persist_result(reader:, evidence:, trial:, private_store:)
            ids = trial.fetch(:ids)
            aliases = trial.fetch(:alias_record)
            public_store = STORE.new(root: File.join(@root, 'confirmation'), bytes: 4_194_304)
            plan_definition = reader.send(:confirmation_plan, trial:  reader.send(:normalize_trial, trial: trial),
                                                              parent: @winner.fetch(:parent))
            plan = public_store.write(name: 'plan.json', payload: { definition:      plan_definition,
                                                                    input_digest:    CODEC.digest(value: plan_definition),
                                                                    frozen_at:       ::Time.now.utc.iso8601(6),
                                                                    native_pid:      ::Process.pid,
                                                                    reader_identity: { type: 'fixture', source_sha256: '0' * 64 } })
            score = public_store.write(name: 'scorecard.json', payload: { plan_id: plan[:id], status: 'scored',
                                                                          lost_prior_positives: { ids[:g1] => [] },
                                                                          scores: trial[:arms].to_h { |arm| [arm, 20] } })
            decision = public_store.write(name: 'decision.json', payload: { plan_id: plan[:id], scorecard_id: score[:id],
                                                                             status: 'win', subject_arm_id: ids[:g1] })
            persist_vectors(trial: trial, aliases: aliases, private_store: private_store, public_store: public_store)
            private_store.write(name: 'result.json', payload: {
                                  status: 'scored', parent: @winner.fetch(:parent), trial_id: @enrollment.fetch(:trial_id),
                                  reference: { kind: 'successor_confirmation', id: plan[:id], record_sha256: score[:record_sha256] },
                                  implementations: reader.send(:build_implementation_identities, alias_record: aliases, evidence: evidence),
                                  native: { plan_id: plan[:id], scorecard_id: score[:id], decision_id: decision[:id], status: 'win' },
                                  costs: { output_tokens: trial[:order].size, max_output_tokens: 1,
                                           provider_calls: trial[:order].size, max_revisions: 1 },
                                  receipt: { score:    { scorecard_id: score[:id], record_sha256: score[:record_sha256],
                                                      scores: trial[:arms].to_h { |arm| [arm, 20] } },
                                             decision: { decision_id: decision[:id], record_sha256: decision[:record_sha256],
                                                         status: 'win', reason: nil } }
                                })
          end

          def persist_vectors(trial:, aliases:, private_store:, public_store:)
            arm_stores = {}
            trial[:order].each do |slot|
              key = CODEC.digest(value: slot)
              slot_key = CODEC.digest(value: slot.slice(:arm_id, :case_id))
              request_id = "fixture-req-#{slot_key}"
              call_id = "fixture-call-#{slot_key}"
              observed_at = ::Time.now.utc.iso8601(6)

              passed = slot[:arm_id] == trial[:ids][:g1] || trial[:case_ids].index(slot[:case_id]) < 18
              public_store.write(name: "vector-#{key}.json", payload: {
                                   arm_id: slot[:arm_id], case_id: slot[:case_id],
                                   assessment_status: 'assessed', checks: [{ id: slot[:case_id], status: passed ? 'passed' : 'failed' }]
                                 })
              public_store.write(name: "execution-#{key}.json", payload: {
                                   proof: slot.merge(implementation_sha256: aliases[:implementation_digests].fetch(slot[:arm_id]))
                                 })
              private_store.write(name: "conf-slot-#{key}.json", payload: slot.merge(
                evaluation:     { status: 'assessed' },
                request_id:     request_id,
                transfer_proof: { request_id: request_id, observed_at: observed_at,
                                  job_ref: { pid: ::Process.pid, id: call_id },
                                  raw_source_sha256: aliases[:implementation_digests].fetch(slot[:arm_id]),
                                  implementation_sha256: aliases[:implementation_digests].fetch(slot[:arm_id]) }
              ))
              arm_store = arm_stores[slot[:arm_id]] ||= begin
                directory = File.join(@root, 'confirmation-arms', slot[:arm_id])
                STORE.new(root: directory, bytes: 4_194_304)
              end
              arm_store.write(name: "transfer-invocation-#{slot_key}.json", payload: {
                                request_id: request_id, call_id: call_id,
                                metadata: { request_id: request_id, tokens: { output: 1 },
                                            routing: { provider: 'fixture' },
                                            stop: { reason: 'end_turn' },
                                            output_limit: { requested_max_tokens: 65_536, effective_max_tokens: 65_536 } },
                                raw: '{}', raw_sha256: Digest::SHA256.hexdigest('{}'),
                                observed_at: observed_at
                              })
            end
          end

          def pin(root:, name:, bytes:)
            path = File.join(root, name)
            File.open(path, 'wx', 0o400) { |file| file.write(bytes) }
            { path: name, sha256: Digest::SHA256.hexdigest(bytes) }
          end
        end
      end
    end
  end
end
