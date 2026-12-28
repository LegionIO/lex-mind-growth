# frozen_string_literal: true

require 'bundler/setup' if ENV['BUNDLE_GEMFILE']
require 'legion/extensions/mind_growth/contract/template_catalog'

# Test-only compiled catalog entry. A fresh worker loads this same descriptor;
# a parent-process stub alone cannot establish cold profile compatibility.
module NondefaultSiblingCatalog
  FEATURE_SET = 'sibling_protocol_fixture'

  BUILDER = Legion::Extensions::MindGrowth::Contract::Templates::CodegenSibling.dup.tap do |value|
    definition = value.const_get(:DEFINITION, false)
    value.send(:remove_const, :DEFINITION)
    value.const_set(:DEFINITION, definition.merge(id: 'sibling-protocol-fixture', feature_set: FEATURE_SET).freeze)
  end.freeze

  def self.entries
    Legion::Extensions::MindGrowth::Contract::TemplateCatalog.entries.map do |entry|
      next entry unless entry[:feature_set] == 'codegen_sibling_v1'

      entry.merge(id: 'sibling-protocol-fixture', feature_set: FEATURE_SET, builder: BUILDER).freeze
    end.freeze
  end

  def self.worker_arguments(arguments:)
    index = arguments.index { |value| value.is_a?(String) && value.end_with?('/helpers/successor_worker.rb') }
    return arguments unless index

    arguments[0...index] + ['-r', File.realpath(__FILE__)] + arguments[index..]
  end

  module ColdLaunch
    def spawn(*arguments, **)
      super(*NondefaultSiblingCatalog.worker_arguments(arguments: arguments), **)
    end
  end
end

# The production worker, its channel and its actual execution remain intact.
# Only this permanent regression loads a different trusted compiled catalog.
if $PROGRAM_NAME.end_with?('/helpers/successor_worker.rb')
  catalog = Legion::Extensions::MindGrowth::Contract::TemplateCatalog
  entries = NondefaultSiblingCatalog.entries
  catalog.send(:remove_const, :ENTRIES)
  catalog.const_set(:ENTRIES, entries)
  Process.singleton_class.prepend(NondefaultSiblingCatalog::ColdLaunch)
end
