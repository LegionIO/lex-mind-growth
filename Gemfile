# frozen_string_literal: true

source 'https://rubygems.org'
gemspec

group :test do
  gem 'json_schemer', '~> 2.4'
  gem 'legion-mcp', '>= 0.9.14', require: false
  gem 'lex-agentic-affect', '>= 0.1.20', require: false
  gem 'lex-agentic-learning', '>= 0.1.25', require: false
  gem 'lex-agentic-self', '>= 0.1.34', require: false
  gem 'lex-codegen', '>= 0.2.25', require: false
  gem 'lex-eval', '>= 0.3.60', require: false
  gem 'lex-exec', '>= 0.1.25', require: false
  gem 'lex-llm', '>= 0.8.20', require: false
  gem 'lex-llm-vllm', '>= 0.4.9', require: false
  gem 'lex-synapse', '>= 0.4.57', require: false
  gem 'rake'
  gem 'rspec', '~> 3.13'
  gem 'rspec_junit_formatter'
  gem 'rubocop', '~> 1.75'
  gem 'rubocop-legion', '~> 0.1.7'
  gem 'rubocop-rake'
  gem 'rubocop-rspec'
  gem 'simplecov'
end

scoped_gem_home = if ENV.fetch('GEM_HOME', nil) && File.directory?(ENV.fetch('GEM_HOME', nil)) && File.directory?(Gem.dir) &&
                     File.realpath(ENV.fetch('GEM_HOME', nil)) == File.realpath(Gem.dir) &&
                     File.realpath(Gem.dir).start_with?("#{File.realpath(__dir__)}/") &&
                     File.directory?(File.join(Gem.dir, '.ci-dependencies'))
                    File.realpath(Gem.dir)
                  end
companions = scoped_gem_home ? File.join(scoped_gem_home, '.ci-dependencies') : File.expand_path('.ci-dependencies', __dir__)
lockfile File.join(scoped_gem_home, 'Gemfile.lock') if scoped_gem_home
companion_paths = {
  'legion-llm'    => '../../legion-llm',
  'lex-coldstart' => '../lex-coldstart'
}
companion_paths['lex-factory'] = '../../extensions-code/lex-factory' if scoped_gem_home
companion_paths.each do |name, relative_path|
  path = File.directory?(companions) ? File.join(companions, name) : File.expand_path(relative_path, __dir__)
  path = File.realpath(path) if scoped_gem_home && File.directory?(path)
  gem name, path: path, require: false if File.directory?(path) && File.file?(File.join(path, "#{name}.gemspec"))
end
