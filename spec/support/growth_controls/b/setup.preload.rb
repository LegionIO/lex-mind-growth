# frozen_string_literal: true

# Dependency setup only; Eval owns canonical target/dependency loading.
require 'prism'
require 'legion/json'
require 'legion/logging'
require 'legion/settings'
require 'legion/extensions/mind_growth/settings'
require 'legion/extensions/codegen/helpers/constants'
require 'legion/extensions/codegen/runners/generate'
require 'legion/extensions/codegen/runners/template'
require 'legion/extensions/codegen/runners/validate'
require 'legion/extensions/codegen/runners/from_gap'
require 'legion/extensions/codegen/runners/review_handler'
require 'legion/extensions/codegen/client'

Legion::Settings.get.load_module_settings(extensions: { mind_growth: Legion::Extensions::MindGrowth.default_settings })
raise 'Verification child adoption must stay disabled' unless Legion::Settings[:extensions][:mind_growth][:local_adoption][:enabled] == false
