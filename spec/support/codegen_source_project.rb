# frozen_string_literal: true

require 'digest/sha2'

# Source-edit exercises require an actual project; runtime APIs still load the
# published gem. The fixture never changes Bundler's selected specification.
module CodegenSourceProject
  def self.root
    growth = Gem.loaded_specs.fetch('lex-mind-growth').full_gem_path
    paths = [File.join(growth, '.ci-dependencies', 'lex-codegen'), File.expand_path('../../extensions-code/lex-codegen', growth)]
    project = paths.find { |path| File.directory?(File.join(path, '.git')) }
    raise 'checked-out Codegen source project is required for source-edit exercises' unless project

    installed = Gem.loaded_specs.fetch('lex-codegen').full_gem_path
    %w[sibling_context sibling_validation].each do |name|
      relative = "lib/legion/extensions/codegen/helpers/#{name}.rb"
      unless Digest::SHA256.file(File.join(project, relative)).hexdigest == Digest::SHA256.file(File.join(installed, relative)).hexdigest
        raise 'Codegen source fixture differs from the installed target bytes'
      end
    end
    File.realpath(project)
  end
end
