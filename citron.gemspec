require_relative 'lib/citron/version'

Gem::Specification.new do |s|
  s.name = 'citron'
  s.version = Citron::VERSION
  s.summary = 'The Citron launcher, OpenAI-compatible Rack helper and prompt cache for Citron engines'
  s.authors = ['Kazuho Oku']
  s.license = 'MIT'
  s.required_ruby_version = '>= 3.2'
  # The llama.cpp chat UI as rake chat_ui builds it, without llama.cpp itself.
  s.files = Dir['lib/**/*.rb', 'bin/citron', 'LICENSE', 'README.md', 'build/citron-ui/LICENSE', 'build/citron-ui/dist/**/*']
  s.bindir = 'bin'
  s.executables = ['citron']
  s.add_dependency 'rack', '~> 3.0'
  s.add_dependency 'rackup', '~> 2.1'
  s.add_dependency 'webrick', '~> 1.8'
end
