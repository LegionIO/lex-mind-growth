# frozen_string_literal: true

# Dependency-only setup: never require either source-snapshot target here.
require 'digest/sha2'
require 'legion/settings'
require 'legion/extensions/factory/settings'

Legion::Settings.get.load_module_settings(extensions: { factory: Legion::Extensions::Factory.default_settings })
