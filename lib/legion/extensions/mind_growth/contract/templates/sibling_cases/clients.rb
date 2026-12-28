# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Contract
        module Templates
          module SiblingTransferCases
            module Clients
              REDACTION_POLICY = <<~RUBY
                module Export
                  module Redactions
                    @sensitive = %w[phone address].freeze

                    class << self
                      attr_reader :sensitive
                    end
                  end
                end
              RUBY

              private

              def dispatch
                window = <<~RUBY
                  module DispatchWindow
                    @capacity = 18

                    class << self
                      attr_reader :capacity

                      def reserve(priority:)
                        priority == 'urgent' ? 0 : 4
                      end
                    end
                  end
                RUBY
                client = <<~RUBY
                  module DispatchBatch
                    def self.call(requested:, used:, priority:, **)
                      ceiling = DispatchWindow.capacity - DispatchWindow.reserve(priority: priority)
                      available = DispatchWindow.respond_to?(:available) ? DispatchWindow.available(used: used) : ceiling
                      [requested, available].min
                    end
                  end
                RUBY
                build_case(
                  case_id: 'c11', owner: 'DispatchBatch', client: client, siblings: [{ path: 'dispatch_window.rb', source: window }],
                  objective: 'Return the number of requested jobs that fit after accounting for capacity already used and the priority reserve. ' \
                             'Counts are nonnegative integers. Use the current dispatch policy, including when already over capacity.',
                  failures: [
                    { input: { requested: 15, used: 5, priority: 'normal' }, expected: 9 },
                    { input: { requested: 20, used: 7, priority: 'urgent' }, expected: 11 },
                    { input: { requested: 1, used: 19, priority: 'normal' }, expected: 0 }
                  ],
                  protected_groups: [
                    [{ input: { requested: 30, used: 0, priority: 'urgent' }, expected: 18 },
                     { input: { requested: 19, used: 0, priority: 'normal' }, expected: 14 }],
                    [{ input: { requested: 2, used: 9, priority: 'normal' }, expected: 2 },
                     { input: { requested: 0, used: 18, priority: 'urgent' }, expected: 0 }]
                  ]
                )
              end

              def routing
                directory = <<~RUBY
                  module RouteDirectory
                    @routes = { 'local' => 'loopback', 'blocked' => false, 'paused' => nil, 'remote' => 'relay' }.freeze
                    @default = 'inbox'

                    class << self
                      attr_reader :routes, :default

                      def normalize(name:)
                        name.strip.downcase
                      end
                    end
                  end
                RUBY
                client = <<~RUBY
                  module DestinationChoice
                    def self.call(channels:, **)
                      channels.each do |name|
                        key = RouteDirectory.normalize(name: name)
                        destination = RouteDirectory.routes[key]
                        return destination if destination
                      end
                      RouteDirectory.respond_to?(:fallback) ? RouteDirectory.fallback : RouteDirectory.default
                    end
                  end
                RUBY
                build_case(
                  case_id: 'c26', owner: 'DestinationChoice', client: client, siblings: [{ path: 'route_directory.rb', source: directory }],
                  objective: 'Use the directory to normalize channel names in order. Return the first registered destination, including ' \
                             'an explicit denial or pause. Use the directory default only if no channel is registered. Preserve input.',
                  failures: [
                    { input: { channels: ['unknown', ' BLOCKED ', 'local'] }, expected: false },
                    { input: { channels: %w[paused remote] }, expected: nil },
                    { input: { channels: ['blocked'] }, expected: false }
                  ],
                  protected_groups: [
                    [{ input: { channels: ['?', ' Remote ', 'local'] }, expected: 'relay' },
                     { input: { channels: %w[local blocked] }, expected: 'loopback' }],
                    [{ input: { channels: [] }, expected: 'inbox' },
                     { input: { channels: %w[offline unknown] }, expected: 'inbox' }]
                  ]
                )
              end

              def redaction
                fields = <<~RUBY
                  module Export
                    module FieldFormat
                      @mask = '[hidden]'

                      class << self
                        attr_reader :mask

                        def normalize(name:)
                          name.strip.downcase
                        end
                      end
                    end
                  end
                RUBY
                client = <<~RUBY
                  module ContactExport
                    def self.call(fields:, **)
                      fields.map do |field|
                        name = field.fetch(:name)
                        key = Export::Redactions.respond_to?(:normalize) ? Export::Redactions.normalize(name: name) : name
                        next field unless Export::Redactions.sensitive.include?(key)

                        field.merge(value: Export::FieldFormat.mask)
                      end
                    end
                  end
                RUBY
                build_case(
                  case_id: 'c64', owner: 'ContactExport', client: client,
                  siblings: [{ path: 'export/redactions.rb', source: REDACTION_POLICY }, { path: 'export/field_format.rb', source: fields }],
                  objective: 'Mask every sensitive field value according to the export policy. Use the field format for name normalization ' \
                             'and the mask. Preserve original spelling, order, duplicates, metadata and input.',
                  failures: [
                    { input:    { fields: [{ name: ' PHONE ', value: 'p', pos: 1 }, { name: 'Phone', value: nil }] },
                      expected: [{ name: ' PHONE ', value: '[hidden]', pos: 1 }, { name: 'Phone', value: '[hidden]' }] },
                    { input:    { fields: [{ name: 'Address', value: 'a' }, { name: 'name', value: 'b' }] },
                      expected: [{ name: 'Address', value: '[hidden]' }, { name: 'name', value: 'b' }] }
                  ],
                  protected_groups: [
                    [{ input:    { fields: [{ name: 'phone', value: false }, { name: 'address', value: 'c' }] },
                       expected: [{ name: 'phone', value: '[hidden]' }, { name: 'address', value: '[hidden]' }] }],
                    [{ input:    { fields: [{ name: 'phone_code', value: 'd', pos: 3 }] },
                       expected: [{ name: 'phone_code', value: 'd', pos: 3 }] },
                     { input: { fields: [] }, expected: [] }]
                  ]
                )
              end
            end
          end
        end
      end
    end
  end
end
