# frozen_string_literal: true

require 'digest/sha2'
require 'tmpdir'
require 'fileutils'
require 'legion/json'
require 'legion/extensions/codegen/helpers/sibling_context'
require 'legion/extensions/codegen/helpers/sibling_validation'
require 'legion/extensions/mind_growth/contract/templates/sibling_transfer_cases'
require 'legion/extensions/mind_growth/helpers/transfer_verifier'

RSpec.describe Legion::Extensions::MindGrowth::Contract::Templates::SiblingTransferCases do
  def sha(bytes) = Digest::SHA256.hexdigest(bytes)

  let(:cases) { described_class.cases }

  describe '.case_manifest' do
    it 'resolves every frozen transfer file through the native package-root reader' do
      Dir.mktmpdir('sibling-manifest-') do |directory|
        root = File.realpath(directory)
        rows = cases.map do |entry|
          row = entry[:metadata].merge(case_id: entry[:case_id])
          entry[:files].each do |key, material|
            relative = "transfer/#{entry[:case_id]}/#{material[:path]}"
            path = File.join(root, relative)
            FileUtils.mkdir_p(File.dirname(path))
            File.binwrite(path, material[:bytes])
            row[key] = { path: relative, sha256: sha(material[:bytes]) }
          end
          row
        end
        transfer = File.join(root, 'transfer')
        File.binwrite(File.join(transfer, 'case_manifest.json'), Legion::JSON.dump(described_class.case_manifest(rows: rows)))
        reader = Legion::Extensions::MindGrowth::Helpers::TransferVerifier.new(root: transfer)
        rows.each do |row|
          inputs = reader.case_inputs(case_id: row[:case_id])
          expect(inputs).to include(case_id: row[:case_id], module_name: row[:owner],
                                    required_checks: row[:required_checks], required_vectors: row[:required_vectors])
        end
      end
    end
  end

  let(:repair_lines) do
    {
      'c11' => {
        from: 'available = DispatchWindow.respond_to?(:available) ? DispatchWindow.available(used: used) : ceiling',
        to:   'available = [ceiling - used, 0].max'
      },
      'c26' => {
        from: 'return destination if destination',
        to:   'return destination if RouteDirectory.routes.key?(key)'
      },
      'c64' => {
        from: 'key = Export::Redactions.respond_to?(:normalize) ? Export::Redactions.normalize(name: name) : name',
        to:   'key = Export::FieldFormat.normalize(name: name)'
      }
    }.freeze
  end

  def verify_case(entry:, source:)
    meta = entry[:metadata]
    sealed_bytes = entry[:files][:sealed_data_file][:bytes]
    sealed_sha = sha(sealed_bytes)

    Dir.mktmpdir("sibling-cases-#{entry[:case_id]}") do |dir|
      sealed_path = File.join(dir, 'sealed.json')
      File.binwrite(sealed_path, sealed_bytes)
      Legion::Extensions::MindGrowth::Helpers::TransferVerifier.verify_staged(
        case_id: entry[:case_id], module_name: meta[:owner],
        required_checks: meta[:required_checks],
        regression_checks: meta[:regression_checks],
        required_vectors: meta[:required_vectors],
        source: source, source_sha256: sha(source),
        sealed_data: { path: sealed_path, sha256: sealed_sha }
      )
    end
  end

  describe 'native baseline failures and protected checks' do
    it 'broken source fails the failing check but passes regression checks' do
      isolation_available = Legion::Extensions::Exec::Helpers::IsolatedRuby.sandbox_available?
      expect(isolation_available).to be(true) if RUBY_PLATFORM.include?('darwin')
      skip 'sandbox-exec unavailable' unless isolation_available

      cases.each do |entry|
        source = entry[:files][:source_file][:bytes]
        result = verify_case(entry: entry, source: source)

        expect(result).to include(case_id: entry[:case_id], status: 'assessed')

        failing_ids = entry[:metadata][:required_checks] - entry[:metadata][:regression_checks]
        failing_ids.each do |check_id|
          check = result[:checks].find { |c| c[:id] == check_id }
          expect(check[:passed]).to be(false),
                                    "#{check_id} should fail on broken source for #{entry[:case_id]}"
        end

        entry[:metadata][:regression_checks].each do |check_id|
          check = result[:checks].find { |c| c[:id] == check_id }
          expect(check[:passed]).to be(true),
                                    "regression check #{check_id} should pass on broken source for #{entry[:case_id]}"
        end
      end
    end
  end

  describe 'positive controls with correct repairs' do
    it 'correct repair passes every check' do
      isolation_available = Legion::Extensions::Exec::Helpers::IsolatedRuby.sandbox_available?
      expect(isolation_available).to be(true) if RUBY_PLATFORM.include?('darwin')
      skip 'sandbox-exec unavailable' unless isolation_available

      cases.each do |entry|
        repair = repair_lines.fetch(entry[:case_id])
        source = entry[:files][:source_file][:bytes]
        fixed = source.sub(repair[:from], repair[:to])
        expect(fixed).not_to eq(source), "repair did not modify source for #{entry[:case_id]}"

        result = verify_case(entry: entry, source: fixed)

        expect(result).to include(case_id: entry[:case_id], status: 'assessed', passed: true)
        result[:checks].each do |check|
          expect(check[:passed]).to be(true),
                                    "check #{check[:id]} should pass on repaired source for #{entry[:case_id]}"
        end
      end
    end
  end
end
