# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/selected_growth_request'
require 'legion/extensions/exec/helpers/source_manifest'
require 'legion/extensions/exec/helpers/isolated_ruby'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::SelectedGrowthRequest, 'neutral selected material projection' do
  subject(:projection) { described_class.new }

  let(:reference) { { worker_id: 'selected-worker', generation_id: 'a' * 64, selection_id: 'b' * 64, manifest_sha256: 'c' * 64 } }
  let(:selection) { { success: true, classification: 'managed_assessment', reference: reference, source_set_sha256: 'd' * 64 } }
  let(:public_input) { " {\n  \"siblings\": []\n }\n" }
  let(:context) { { tenant_id: 'owner-tenant' } }
  let(:owner) { Module.new }
  let(:identity) do
    { project_ref: 'next-project', request_ref: 'next-request', request_revision: 1, request_digest: 'e' * 64, scope_ref: 'next-scope' }
  end
  let(:runtime) { Legion::Extensions::Exec::Helpers::IsolatedRuby.runtime }
  let(:entry) do
    bytes = File.binread(File.expand_path('../../../../fixtures/native_codegen_context_0_2_33.rb', __dir__))
    { path: 'lib/legion/extensions/codegen/helpers/sibling_context.rb', role: 'source', mode: 0o644, bytes: bytes,
      byte_length: bytes.bytesize, sha256: sha(bytes) }
  end
  let(:manifest) do
    value = { schema_version: 1, entries: [entry], dependencies: [], entry: entry[:path],
              receiver: 'Legion::Extensions::Codegen::Helpers::SiblingContext', method: 'sibling_api_contract', calling_convention: 'keyword' }
    value.merge(source_set_digest: Legion::Extensions::Exec::Helpers::SourceManifest.new(document: value).source_set_digest)
  end
  let(:descriptor) { { manifest: manifest, runtime: runtime, source_set_digest: manifest[:source_set_digest] } }
  let(:assignment) do
    { action: 'observe', operation_id: 'observe-next', runtime: runtime,
      exec_manifest: manifest.merge(entries: [entry.except(:bytes).merge(material_ref: 'selected-source-slot')]),
      public_input_ref: 'public-input-slot', public_input_digest: sha(public_input) }
  end
  let(:adoption) do
    instance_double(Legion::Extensions::MindGrowth::Helpers::LocalAdoption,
                    pending_selection: selection, snapshot: { reference: reference },
                    producer_requests: [{ project_ref: 'earlier-project', request_ref: 'earlier-request' }],
                    load_selected: { success: true, loaded: false, descriptor_ready: true, reference: reference, execution_descriptor: descriptor })
  end

  before do
    # Selected-source/native project readers are the controlled boundary here.
    # Publication and cold execution are covered by managed_adoption_spec.
    allow(Legion::Extensions::MindGrowth::Helpers::LocalAdoption).to receive(:new).and_return(adoption)
    allow(projection).to receive(:resolve_project_custody).with(project_ref: 'next-project', request_ref: 'next-request')
                                                          .and_return(success: true, original: identity, owner: owner, task_context: context)
    allow(owner).to receive(:initial_assignment).with(project_ref: 'next-project', request_ref: 'next-request', task_context: context)
                                                .and_return(success: true, assignment: assignment)
    allow(owner).to receive(:read_material)
      .with(scope_ref: 'next-scope', operation_id: 'observe-next', reference: 'public-input-slot', digest: sha(public_input),
            role: 'public_input', task_context: context)
      .and_return(success: true, material: public_input)
    expect(owner).not_to receive(:commit_material)
    expect(owner).not_to receive(:record_request)
  end

  def sha(bytes) = Digest::SHA256.hexdigest(bytes)

  def prepare
    projection.construction_input(project_ref: 'next-project', request_ref: 'next-request')
  end

  it 'preserves exact original public JSON bytes, actual source bytes and declared slots without admission' do
    result = prepare

    expect(result).to include(success: true, status: :prepared, public_input: public_input, input_digest: sha(public_input),
                              selection: reference, execution_source_set_digest: manifest[:source_set_digest], use_state: :unknown)
    expect(result[:public_input]).to equal(public_input)
    expect(result[:material_updates]).to include(reference: 'selected-source-slot', role: 'source', bytes: entry[:bytes])
    expect(result[:material_updates]).to include(reference: 'public-input-slot', role: 'public_input', bytes: public_input)
    expect(result[:exec_manifest][:entries]).to eq([entry.except(:bytes).merge(material_ref: 'selected-source-slot')])
    expect(result[:exec_manifest][:receiver].encoding).to eq(Encoding::UTF_8)
    expect(assignment[:exec_manifest][:entries].first).not_to have_key(:bytes)
  end

  it 'does not reuse the selected producer request as a new invocation' do
    allow(adoption).to receive(:producer_requests).and_return([{ project_ref: 'next-project', request_ref: 'next-request' }])
    expect(owner).not_to receive(:initial_assignment)
    expect(owner).not_to receive(:read_material)

    expect(prepare).to include(success: false, reason: :selected_producer_request_completed)
  end

  it 'refuses a changed selection before resolving original project inputs' do
    allow(adoption).to receive(:snapshot).and_return(reference: reference.merge(selection_id: '2' * 64))
    expect(owner).not_to receive(:initial_assignment)
    expect(owner).not_to receive(:read_material)

    expect(prepare).to include(success: false, reason: :selected_source_changed)
  end

  it 'does not replace the server-owned runtime to make a descriptor fit' do
    assignment[:runtime] = runtime.merge(executable_sha256: '3' * 64)
    expect(owner).not_to receive(:read_material)

    expect(prepare).to include(success: false, reason: :selected_invocation_mismatch)
  end
end
