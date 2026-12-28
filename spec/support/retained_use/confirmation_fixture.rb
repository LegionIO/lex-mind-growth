# frozen_string_literal: true

require 'fileutils'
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
            order = materials[:cases].flat_map { |row| mapping.values.sort.map { |arm| { arm_id: arm, case_id: row[:case_id] } } }
            trial = { binding: binding, alias_record: aliases, arm_mapping: mapping, arm_aliases: aliases[:confirmation_to_original],
                      ids: ids, arms: mapping.values.sort, case_ids: materials[:cases].map { |row| row[:case_id] }, cases: materials[:cases], order: order }
            private_store = STORE.new(root: File.join(@root, 'confirmation-private'), bytes: 4_194_304)
            private_store.write(name: 'trial.json', payload: trial)
            private_store.write(name: 'alias-mapping.json', payload: aliases)
            public_store = STORE.new(root: File.join(@root, 'confirmation'), bytes: 4_194_304)
            plan = public_store.write(name: 'plan.json', payload: { definition: trial.slice(:arms, :cases, :order) })
            score = public_store.write(name: 'scorecard.json', payload: { plan_id: plan[:id], lost_prior_positives: { ids[:g1] => [] } })
            decision = public_store.write(name: 'decision.json', payload: { plan_id: plan[:id], status: 'win' })
            persist_vectors(trial: trial, aliases: aliases, private_store: private_store, public_store: public_store)
            private_store.write(name: 'result.json', payload: {
                                  status: 'scored', parent: @winner.fetch(:parent), trial_id: @enrollment.fetch(:trial_id),
                                  reference: { kind: 'successor_confirmation', id: plan[:id], record_sha256: score[:record_sha256] },
                                  implementations: reader.send(:build_implementation_identities, alias_record: aliases, evidence: evidence),
                                  native: { plan_id: plan[:id], scorecard_id: score[:id], decision_id: decision[:id], status: 'win' }
                                })
          end

          def persist_vectors(trial:, aliases:, private_store:, public_store:)
            trial[:order].each do |slot|
              key = CODEC.digest(value: slot)
              passed = slot[:arm_id] == trial[:ids][:g1] || trial[:case_ids].index(slot[:case_id]) < 18
              public_store.write(name: "vector-#{key}.json", payload: {
                                   assessment_status: 'assessed', checks: [{ id: slot[:case_id], status: passed ? 'passed' : 'failed' }]
                                 })
              public_store.write(name: "execution-#{key}.json", payload: {
                                   proof: slot.merge(implementation_sha256: aliases[:implementation_digests].fetch(slot[:arm_id]))
                                 })
              private_store.write(name: "conf-slot-#{key}.json", payload: {
                                    evaluation: { status: 'assessed' }, transfer_proof: { request_id: "fixture-#{key}", observed_at: 'fixture-only' }
                                  })
              directory = File.join(@root, 'confirmation-arms', slot[:arm_id])
              FileUtils.mkdir_p(directory, mode: 0o700)
              pin(root: directory, name: "transfer-invocation-#{key}.json", bytes: Legion::JSON.dump({ metadata: { tokens: { output: 1 } } }))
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
