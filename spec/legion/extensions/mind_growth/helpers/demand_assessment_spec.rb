# frozen_string_literal: true

require 'tmpdir'
require 'legion/extensions/mind_growth/helpers/contract_preparation'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::ContractPreparation, 'bounded demand assessment' do
  subject(:preparation) { described_class.new(root: @root) }

  let(:reference) { { reference: "preparation:#{'1' * 16}:#{'2' * 64}", sha256: '3' * 64 } }
  let(:request) do
    { schema_version: 1, kind: 'technical_need', need_ref: 'local-need', need_revision: 1,
      scope_ref: 'local-scope', scope_revision: 1,
      obligation: { description: 'Preserve the original supplied meaning.', clauses: [], check_ref: nil, behavior_ref: nil },
      source_manifest_ref: nil, output_area_ref: nil, parent: { state: 'unknown', reference: nil },
      search: { catalog_revision: 'catalog-1', domain_ref: reference, considered_operations: [], considered_workflows: [], excluded: [] },
      evidence: [], reconsideration: { state: 'open', welcome: true, events: [] }, limits: {} }
  end

  around do |example|
    Dir.mktmpdir('demand-assessment-', Etc.systmpdir) do |directory|
      @root = File.realpath(directory)
      example.run
    end
  end

  before do
    expect(Legion::LLM).not_to receive(:chat)
    expect(Legion::LLM).not_to receive(:structured)
    expect(preparation).not_to receive(:materialize_template)
  end

  it 'refuses unsupported request versions without interpreting them as historical preparation' do
    result = preparation.assess_request(request: request.merge(schema_version: 99), inventory: {})
    expect(result).to include(success: false, status: 'refused', disposition: 'wait', reason: 'unsupported_schema')
  end

  it 'reports unreadable retained evidence rather than treating it as an empty observation set' do
    directory = File.join(@root, 'contract-preparation')
    FileUtils.mkdir_p(directory, mode: 0o700)
    File.write(File.join(directory, "#{'a' * 16}-#{'b' * 64}.json"), '{')
    expect(preparation.assessment_records).to include(success: false, reason: :evidence_unavailable, records: [])
  end

  it 'rejects unknown members and non-JSON input before consulting independent receipts' do
    [request.merge(candidate_class: 'ArbitraryReceiver'), request.merge(need_revision: :latest), []].each do |invalid|
      result = preparation.assess_request(request: invalid, inventory: {})
      expect(result).to include(success: false, status: 'refused', disposition: 'wait', reason: 'invalid_request')
    end
  end

  it 'enforces the byte bound before canonical hashing or receipt resolution' do
    expect(Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet).not_to receive(:canonical_digest)
    oversized = request.merge(obligation: request[:obligation].merge(description: 'x' * 65_537))
    result = preparation.assess_request(request: oversized, inventory: {})
    expect(result).to include(success: false, status: 'refused', disposition: 'wait', reason: 'resource_limit')
  end

  it 'rejects raised, unknown and non-integer resource limits without performing inference' do
    [{ model_requests: 1 }, { inventory_operations: 257 }, { request_bytes: '65536' }, { new_permission: 1 }].each do |limits|
      result = preparation.assess_request(request: request.merge(limits: limits), inventory: {})
      expect(result).to include(success: false, status: 'refused', disposition: 'wait', reason: 'invalid_request')
    end
  end

  context 'with retained original request and independent receipt data' do
    # These inert receipts verify calculation and custody mechanics only.
    # They are not observations of live registration, qualification or use.
    let(:identity) { { need_ref: 'local-need', need_revision: 1, scope_ref: 'local-scope', scope_revision: 1 } }
    let(:check_result) { 'pass' }
    let(:operations) do
      [{ extension: 'lex-input-fixture', runner: 'reader', function: 'read_value', behavior: nil,
         source: { gem: 'lex-input-fixture', revision: 'fixture-r1', digest: 'a' * 64 },
         availability: { dispatchable: true, registered: false }, scope: { kind: :local } }]
    end
    let(:inventory) do
      { version: 1, generation: 1, catalog_revision: 'catalog-1', complete: true,
        reasons: [], operations: operations, offers: [], workflows: [], unavailable: [] }
    end
    let(:rows) do
      operations.each_with_index.map do |operation, index|
        subject = operation_key(operation: operation)
        vector = [{ subject_key: subject, source_digest: operation[:source][:digest] }]
        proof = receipt(kind: 'assessment_check', payload: { clause_id: 'meaning', result: check_result }, vector: vector)
        { id: "fit-#{index}", kind: 'operation_fit', subject_key: subject, source_vector: vector,
          checks: [{ clause_id: 'meaning', result: check_result, proof_ref: proof }], links: [], proof_refs: [proof], basis: 'measured' }
      end
    end
    let(:search_domain) do
      { catalog_revision: 'catalog-1', considered_operations: operations.map { |operation| operation_key(operation: operation) },
        considered_workflows: [], excluded: [], complete: true, compositions: [] }
    end
    let(:reference) do
      receipt(kind: 'assessment_domain', source_kind: 'scoped_search',
              payload: { catalog_scope: { kind: 'local' }, domain: search_domain, evidence_digests: rows.to_h { |row| [row[:id], canonical(value: row)] } })
    end
    let(:request) do
      super().merge(obligation: { description: 'Retain the supplied meaning.',
                                 clauses: [{ id: 'meaning', dimension: 'output_meaning', requirement: 'Return the original useful value.' }],
                                 check_ref: nil, behavior_ref: nil }, evidence: rows,
                    search: { catalog_revision: 'catalog-1', domain_ref: reference,
                              considered_operations: operations.map do |operation|
                                operation_key(operation: operation)
                              end, considered_workflows: [], excluded: [] })
    end
    let(:original) { receipt(kind: 'original_request', payload: request, source_kind: 'local_owner') }

    before do
      stub_const('Legion::Extensions::Catalog::Registry', Module.new)
      allow(Legion::Extensions::Catalog::Registry).to receive(:operation_snapshot).with(scope: { kind: 'local' }).and_return(inventory)
    end

    def canonical(value:, **)
      Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.canonical_digest(value: value)
    end

    def operation_key(operation:, **)
      source = operation[:source]
      canonical(value: [operation[:extension], operation[:runner], operation[:function], source[:gem], source[:revision], source[:digest]])
    end

    def receipt(kind:, payload:, source_kind: 'external_evaluator', vector: [], **)
      @receipt_number = (@receipt_number || 0) + 1
      id = format('%016x', @receipt_number)
      proof = canonical(value: payload)
      record = identity.merge(schema_version: 1, record_kind: kind, weakness_id: id, payload: payload, source_vector: vector,
                              proof_sha256: proof, source: { owner: 'independent-fixture-author', kind: source_kind,
                                                           reference: "fixture-source-#{id}", sha256: proof })
      record[:record_sha256] = canonical(value: record)
      directory = File.join(@root, 'contract-preparation')
      FileUtils.mkdir_p(directory, mode: 0o700)
      File.open(File.join(directory, "#{id}-#{record[:record_sha256]}.json"), 'wx', 0o400) { |file| file.write(Legion::JSON.dump(record)) }
      { reference: "preparation:#{id}:#{record[:record_sha256]}", sha256: record[:record_sha256] }
    end

    it 'advises reuse for independently fitting unannotated input and reopens the exact immutable assessment on replay' do
      result = preparation.assess_request(request: request, inventory: inventory, original_request: original)
      expect(result).to include(status: 'assessed', disposition: 'reuse', reason: 'direct_fit', selected_subject_key: nil)
      saved = preparation.assessment_records
      expect(saved[:count]).to eq(1)
      parts = saved[:records].first[:reference][:reference].split(':')
      record = Legion::JSON.load(File.read(File.join(@root, 'contract-preparation', "#{parts[1]}-#{parts[2]}.json")))
      expect(record[:original_request]).to eq(original)
      cold = described_class.new(root: @root)
      expect(cold.assess_request(request: request, inventory: inventory, original_request: original)).to eq(result)
      expect(cold.assessment_records).to eq(saved)
      expect(cold.registered_contracts).to eq([])
    end

    it 'withholds publication when the actual catalog changes after calculation' do
      allow(Legion::Extensions::Catalog::Registry).to receive(:operation_snapshot).and_return(inventory.merge(generation: 2, catalog_revision: 'catalog-2'))
      result = preparation.assess_request(request: request, inventory: inventory, original_request: original)
      expect(result).to include(status: 'held', disposition: 'wait', reason: 'stale_inventory')
      expect(preparation.assessment_records[:count]).to eq(0)
    end

    it 'retains withdrawal across an inventory change until the original owner records a matching reopen event' do
      expect(preparation.assess_request(request: request, inventory: inventory, original_request: original)[:disposition]).to eq('reuse')
      closed = request.merge(reconsideration: { state: 'closed', welcome: false, events: [] })
      closure = receipt(kind: 'original_request', payload: closed, source_kind: 'local_owner')
      result = preparation.assess_request(request: closed, inventory: nil, original_request: closure)
      expect(result).to include(reason: 'withdrawn', status: 'held', inventory_revision: nil)
      expect(preparation.assessment_records[:count]).to eq(2)

      current = inventory.merge(generation: 2, catalog_revision: 'catalog-2')
      allow(Legion::Extensions::Catalog::Registry).to receive(:operation_snapshot).and_return(current)
      domain = receipt(kind: 'assessment_domain', source_kind: 'scoped_search', payload: {
                         catalog_scope: { kind: 'local' }, domain: search_domain.merge(catalog_revision: 'catalog-2'),
                         evidence_digests: rows.to_h { |row| [row[:id], canonical(value: row)] }
                       })
      event = { kind: 'owner_reopened', subject_ref: 'another-need', after_revision: 1 }
      revised = request.merge(search:          request[:search].merge(catalog_revision: 'catalog-2', domain_ref: domain),
                              reconsideration: { state: 'open', welcome: true, events: [event] })
      owner = receipt(kind: 'original_request', payload: revised, source_kind: 'local_owner')
      held = preparation.assess_request(request: revised, inventory: current, original_request: owner)
      expect(held).to include(reason: 'withdrawn', disposition: 'wait', reconsideration: include(welcome: false, events: []))
      expect(preparation.assessment_records[:count]).to eq(2)

      reopened = revised.merge(reconsideration: revised[:reconsideration].merge(events: [event.merge(subject_ref: request[:need_ref])]))
      owner = receipt(kind: 'original_request', payload: reopened, source_kind: 'local_owner')
      expect(preparation.assess_request(request: reopened, inventory: current, original_request: owner)).to include(disposition: 'reuse', reason: 'direct_fit')
    end

    context 'with two independently fitting original operations' do
      let(:operations) { super() + [super().first.merge(function: 'read_other_value')] }

      it 'retains both fits without selecting a preferred implementation' do
        result = preparation.assess_request(request: request, inventory: inventory, original_request: original)
        expect(result).to include(status: 'held', disposition: 'wait', reason: 'candidate_choice_required', selected_subject_key: nil)
        expect(result[:options].size).to eq(2)
      end
    end

    context 'with original independent construction prerequisites' do
      let(:parent_state) { 'absent' }
      let(:parent_vector) { [] }
      let(:request) do
        value = super()
        criteria = receipt(kind: 'assessment_criteria', payload: { clauses: value[:obligation][:clauses] })
        value.merge(obligation:          value[:obligation].merge(check_ref: criteria),
                    source_manifest_ref: receipt(kind: 'source_manifest', payload: { files: [] }),
                    output_area_ref:     receipt(kind: 'output_area', payload: { reference: 'inert-output-area' }),
                    parent:              { state: parent_state, reference: receipt(kind:    parent_state == 'present' ? 'parent_source_set' : 'parent_absence',
                                                                                   payload: { state: parent_state }, vector: parent_vector) })
      end

      context 'with an independently measured defect in the original parent' do
        let(:parent_state) { 'present' }
        let(:check_result) { 'fail' }
        let(:rows) { super().map { |row| row.merge(kind: 'defect') } }
        let(:parent_vector) { rows.first[:source_vector] }

        it 'advises repair while retaining the original defect evidence' do
          expect(preparation.assess_request(request: request, inventory: inventory, original_request: original)).to include(
            status: 'assessed', disposition: 'repair', reason: 'verified_defect', basis: 'measured'
          )
        end

        context 'when the parent receipt does not bind that exact source' do
          let(:parent_vector) { [] }

          it 'keeps the defect held rather than borrowing another parent' do
            expect(preparation.assess_request(request: request, inventory: inventory, original_request: original)).to include(
              status: 'held', disposition: 'wait', reason: 'parent_unknown'
            )
          end
        end
      end

      context 'with a complete independently bounded failed search' do
        let(:check_result) { 'fail' }
        let(:rows) do
          proof = receipt(kind: 'assessment_coverage', source_kind: 'scoped_search', payload: { domain_sha256: canonical(value: search_domain) })
          super() + [{ id: 'coverage', kind: 'coverage', subject_key: 'f' * 64, source_vector: [], checks: [], links: [], proof_refs: [proof],
                       basis: 'scoped_search' }]
        end

        it 'advises scoped creation only after every current native subject is accounted for' do
          expect(preparation.assess_request(request: request, inventory: inventory, original_request: original)).to include(
            status: 'assessed', disposition: 'create', reason: 'scoped_no_fit', basis: 'scoped_search'
          )
        end
      end

      context 'with an explicitly commissioned alternative alongside a fitting incumbent' do
        let(:rows) do
          proof = receipt(kind: 'commission', source_kind: 'requester',
                          payload: { selected_subject_key: 'f' * 64, purpose: 'Exercise an independent alternative.' })
          super() + [{ id: 'commission', kind: 'commission', subject_key: 'f' * 64, source_vector: [], checks: [], links: [], proof_refs: [proof],
                       basis: 'commissioned_alternative' }]
        end

        it 'keeps the fitting incumbent visible and identifies the requester commission truthfully' do
          result = preparation.assess_request(request: request, inventory: inventory, original_request: original)
          expect(result).to include(disposition: 'create', reason: 'commissioned_alternative', basis: 'commissioned_alternative')
          expect(result[:options].map { |option| option[:disposition] }).to eq(%w[reuse create])
        end
      end
    end

    context 'with original native LOCAL custody' do
      let(:native_context) do
        { task_id: 51, function_id: 61, principal_id: 'process:original-owner', principal_type: :human,
          principal_source: :process, operation_owner: :process, source: 'api' }
      end
      let(:material_bytes) { Legion::JSON.dump(request) }
      let(:material_digest) { Digest::SHA256.hexdigest(material_bytes) }
      let(:native_identity) do
        { project_ref: 'project-native-001', request_ref: 'request-native-001', request_revision: 1,
          request_digest: 'b' * 64, scope_ref: request[:scope_ref] }
      end
      let(:native_request) do
        native_identity.merge(success: true, request: {
                                materials:  [{ role: 'technical_need', reference: 'need-material-001', sha256: material_digest }],
                                operations: { 'assess-001': { input_ref: 'need-material-001', materials: [], outputs: {} } }
                              })
      end
      let(:original) do
        native_identity.merge(operation_id: 'assess-001', material_ref: 'need-material-001', material_digest: material_digest,
                              material_bytes: material_bytes)
      end
      let(:local_owner) { Module.new }
      let(:fleet_owner) { Module.new }

      before do
        stub_const('Legion::Context', Module.new)
        allow(Legion::Context).to receive(:current_task_context).and_return(native_context)
        stub_const('Legion::Extensions::Developer', Module.new)
        stub_const('Legion::Extensions::Developer::Helpers', Module.new)
        stub_const('Legion::Extensions::Developer::Helpers::ProjectRequest', fleet_owner)
        stub_const('Legion::Extensions::Developer::Helpers::LocalProjectRequest', local_owner)
        allow(local_owner).to receive(:local_candidate?).with(task_context: native_context).and_return(true)
        allow(local_owner).to receive(:local?).with(task_context: native_context).and_return(true)
        allow(local_owner).to receive(:resolve_request)
          .with(project_ref: 'project-native-001', request_ref: 'request-native-001', task_context: native_context).and_return(native_request)
        allow(local_owner).to receive(:read_material)
          .with(scope_ref: request[:scope_ref], operation_id: 'assess-001', reference: 'need-material-001',
                digest: material_digest, role: 'technical_need', task_context: native_context)
          .and_return(success: true, material: material_bytes)
        expect(fleet_owner).not_to receive(:resolve_request)
        expect(fleet_owner).not_to receive(:read_material)
      end

      it 'rechecks every native proof through the original LOCAL owner and actual task context' do
        result = preparation.assess_request(request: request, inventory: inventory, original_request: original)

        expect(result).to include(status: 'assessed', disposition: 'reuse', reason: 'direct_fit')
        expect(preparation.assessment_records[:count]).to eq(1)
        expect(local_owner).to have_received(:resolve_request).at_least(:twice)
        expect(local_owner).to have_received(:read_material).at_least(:twice)
      end

      it 'withholds publication after the original native request revision changes' do
        allow(local_owner).to receive(:resolve_request).and_return(native_request, native_request.merge(request_revision: 2))

        expect(preparation.assess_request(request: request, inventory: inventory, original_request: original)).to include(
          status: 'held', disposition: 'wait', reason: 'evidence_unavailable'
        )
        expect(preparation.assessment_records[:count]).to eq(0)
      end
    end

    context 'when meaning is independently unresolved' do
      let(:check_result) { 'unknown' }

      it 'retains unknown meaning and its specific reconsideration observation instead of guessing fit' do
        result = preparation.assess_request(request: request, inventory: inventory, original_request: original)
        expect(result).to include(status: 'held', disposition: 'wait', reason: 'semantic_evidence_required')
        expect(result[:reconsideration][:events]).to include(include(kind: 'behavior_evidence_changed', subject_ref: 'local-need'))
      end
    end
  end
end
