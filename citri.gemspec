require_relative 'lib/citri/version'

Gem::Specification.new do |s|
  s.name = 'citri'
  s.version = Citri::VERSION
  s.summary = 'The Citri launcher, OpenAI-compatible Rack helper and prompt cache for Citri engines'
  s.authors = ['Kazuho Oku']
  s.license = 'MIT'
  s.required_ruby_version = '>= 3.2'
  # The llama.cpp chat UI as rake chat_ui builds it, without llama.cpp itself.
  s.files = Dir['lib/**/*.rb', 'bin/citri', 'LICENSE', 'README.md', 'build/citri-ui/LICENSE', 'build/citri-ui/dist/**/*']
  s.bindir = 'bin'
  s.executables = ['citri']
  s.homepage = 'https://github.com/kazuho/citri'
  s.metadata = {'source_code_uri' => 'https://github.com/kazuho/citri', 'documentation_uri' => 'https://rubydoc.info/gems/citri'}
  s.add_dependency 'rack', '~> 3.0'
  s.add_dependency 'rackup', '~> 2.1'
  s.add_dependency 'webrick', '~> 1.8'
end
