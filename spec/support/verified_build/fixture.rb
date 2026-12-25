# frozen_string_literal: true

require 'open3'
require 'rbconfig'
require 'legion/json'

module VerifiedBuildSupport
  # Every optional dependency and transport double lives in a fresh test child.
  class Fixture
    def initialize(directory:)
      @directory = File.realpath(directory)
    end

    def run(scenario:)
      output = File.join(@directory, "#{scenario}.json")
      root = File.expand_path('../../..', __dir__)
      _, error, status = Open3.capture3(
        { 'LEGION_DNS_BOOTSTRAP' => 'false' }, RbConfig.ruby, '-Ilib', '-Ispec',
        File.join(__dir__, 'child.rb'), @directory, scenario.to_s, output, chdir: root
      )
      raise "Isolated build fixture failed: #{error.byteslice(0, 4096)}" unless status.success? && File.file?(output)

      report = Legion::JSON.load(File.binread(output))
      %i[before_files after_files scaffold_files at_review_files candidate_files].each do |name|
        report[name] = report[name].transform_keys(&:to_s) if report[name].is_a?(Hash)
      end
      report
    end
  end
end
