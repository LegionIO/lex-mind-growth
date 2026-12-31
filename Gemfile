# frozen_string_literal: true

source 'https://rubygems.org'
gemspec

group :test do
  gem 'json_schemer', '~> 2.4'
  gem 'legion-mcp', '>= 0.9.14', require: false
  gem 'lex-agentic-affect', '>= 0.1.20', require: false
  gem 'lex-agentic-learning', '>= 0.1.25', require: false
  gem 'lex-codegen', '>= 0.2.25', require: false
  gem 'lex-eval', '>= 0.3.54', require: false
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

companions = File.expand_path('.ci-dependencies', __dir__)
{
  'legion-llm'       => '../../legion-llm',
  'lex-agentic-self' => '../lex-agentic-self',
  'lex-coldstart'    => '../lex-coldstart'
}.each do |name, relative_path|
  path = File.directory?(companions) ? File.join(companions, name) : File.expand_path(relative_path, __dir__)
  gem name, path: path, require: false if File.directory?(path) && File.file?(File.join(path, "#{name}.gemspec"))
end
