# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      def self.default_settings(**)
        {
          forecast_calibration: { miss_limit: 2, recovery_hits: 2, max_grades: 256 },
          practice:             { history_limit: 256, window_seconds: 2_592_000, attempt_limit: 12, citation_limit: 4, min_failures: 2 }
        }
      end
    end
  end
end
