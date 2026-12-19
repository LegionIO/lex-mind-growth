# frozen_string_literal: true

require 'legion/settings'
require 'legion/extensions/mind_growth/settings'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        module AnalysisSettings
          extend Legion::Settings::Helper

          class << self
            def practice(**)
              policy = section(name: :practice)
              unless policy[:attempt_limit].between?(policy[:min_failures], policy[:history_limit])
                raise ArgumentError, 'practice requires min_failures <= attempt_limit <= history_limit'
              end

              policy
            end

            def forecast_calibration(**)
              policy = section(name: :forecast_calibration)
              unless [policy[:miss_limit], policy[:recovery_hits]].max <= policy[:max_grades]
                raise ArgumentError, 'forecast_calibration miss_limit and recovery_hits must not exceed max_grades'
              end

              policy
            end

            private

            # The standalone Analyzer can run before extension defaults are installed.
            def section(name:)
              defaults = Legion::Extensions::MindGrowth.default_settings
              policy = Legion::Settings::DeepMerge.merge_defaults(defaults: defaults, settings: settings)[name]
              raise ArgumentError, "#{name} must be a hash" unless policy.is_a?(Hash)

              defaults[name].each_key do |key|
                value = policy[key]
                raise ArgumentError, "#{name}.#{key} must be a positive integer" unless value.is_a?(Integer) && value.positive?
              end
              policy.freeze
            end
          end
        end
      end
    end
  end
end
