# frozen_string_literal: true

source 'https://rubygems.org'
gemspec

group :test do
  gem 'json_schemer', '~> 2.4'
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
  'legion-llm'           => '../../legion-llm',
  'legion-mcp'           => '../../legion-mcp',
  'legion-settings'      => '../../legion-settings',
  'lex-agentic-affect'   => '../lex-agentic-affect',
  'lex-agentic-learning' => '../lex-agentic-learning',
  'lex-agentic-self'     => '../lex-agentic-self',
  'lex-codegen'          => '../../extensions-code/lex-codegen',
  'lex-coldstart'        => '../lex-coldstart',
  'lex-eval'             => '../../extensions/lex-eval',
  'lex-exec'             => '../../extensions/lex-exec',
  'lex-llm'              => '../../extensions-ai/lex-llm',
  'lex-synapse'          => '../lex-synapse'
}.each do |name, relative_path|
  path = File.directory?(companions) ? File.join(companions, name) : File.expand_path(relative_path, __dir__)
  gem name, path: path, require: false if File.directory?(path) && File.file?(File.join(path, "#{name}.gemspec"))
end
