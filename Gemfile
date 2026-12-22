# frozen_string_literal: true

source 'https://rubygems.org'
gemspec

group :test do
  gem 'rake'
  gem 'rspec', '~> 3.13'
  gem 'rspec_junit_formatter'
  gem 'rubocop', '~> 1.75'
  gem 'rubocop-legion', '~> 0.1.7'
  gem 'rubocop-rspec'
  gem 'simplecov'
end

gaia = File.expand_path('../../legion-gaia', __dir__)
if File.directory?(gaia) && File.file?(File.join(gaia, 'legion-gaia.gemspec'))
  gem 'legion-gaia', '>= 0.12.0', path: gaia

  # Path gems do not inherit their own Gemfile's local dependency choices.
  %w[legion-apollo legion-data].each do |name|
    path = File.expand_path("../../#{name}", __dir__)
    gem name, path: path if File.directory?(path) && File.file?(File.join(path, "#{name}.gemspec"))
  end

  %w[lex-apollo lex-knowledge lex-mesh lex-privatecore].each do |name|
    path = File.expand_path("../../extensions/#{name}", __dir__)
    gem name, path: path if File.directory?(path) && File.file?(File.join(path, "#{name}.gemspec"))
  end

  %w[lex-agentic-affect lex-agentic-attention lex-agentic-defense lex-agentic-executive
     lex-agentic-homeostasis lex-agentic-imagination lex-agentic-inference lex-agentic-integration lex-agentic-language
     lex-agentic-learning lex-agentic-memory lex-agentic-self lex-agentic-social
     lex-coldstart lex-extinction lex-synapse lex-tick].each do |name|
    path = File.expand_path("../#{name}", __dir__)
    gem name, path: path if File.directory?(path) && File.file?(File.join(path, "#{name}.gemspec"))
  end
end

{
  'legion-llm'  => '../../legion-llm',
  'legion-mcp'  => '../../legion-mcp',
  'lex-codegen' => '../../extensions-code/lex-codegen',
  'lex-exec'    => '../../extensions/lex-exec',
  'lex-llm'     => '../../extensions-ai/lex-llm'
}.each do |name, relative_path|
  path = File.expand_path(relative_path, __dir__)
  gem name, path: path, require: false if File.directory?(path) && File.file?(File.join(path, "#{name}.gemspec"))
end
