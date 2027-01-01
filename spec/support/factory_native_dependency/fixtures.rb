# frozen_string_literal: true

# Public source fixtures for the real Factory → Codegen request boundary.
# The regression replaces only the provider response, not generated diagnostics.
module FactoryNativeDependencyFixtures
  # Public accessor declarations exercise the native sibling API guard.
  SIBLING_WITH_ACCESSORS = <<~RUBY
    # frozen_string_literal: true

    module Legion
      module Data
        class Pool
          attr_reader :size, :timeout
          attr_accessor :max_connections
          attr_writer :min_idle

          def initialize(size: 5)
            @size = size
          end

          def checkout
            :connection
          end
        end
      end
    end
  RUBY

  # The primary target source for the repair task.
  PRIMARY_TARGET = <<~RUBY
    # frozen_string_literal: true

    module Legion
      module Data
        class Connection
          def initialize
            # init
          end
        end
      end
    end
  RUBY

  WORK_ITEM = {
    work_item_id: 'test-42',
    title:        'Fix connection pool',
    source_ref:   'LegionIO/legion-data#42',
    repo:         { name: 'legion-data', owner: 'LegionIO', default_branch: 'main' },
    description:  'Edit `lib/legion/data/connection.rb` and `lib/legion/data/pool.rb`.'
  }.freeze
end
