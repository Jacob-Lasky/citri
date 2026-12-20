require 'rack'
require 'rackup'
require_relative 'open_ai'

module Citron
  # Serves an engine over HTTP, with the llama.cpp chat UI at /.
  module Server
    ROOT = File.expand_path('../..', __dir__)
    UI_DIRS = %w[deps/llama.cpp/ui/apps/chat/dist build/citron-ui/dist].map { |p| File.join(ROOT, p) }.freeze
    MIME_TYPES = {'.webmanifest' => 'application/manifest+json', '.mjs' => 'application/javascript', '.wasm' => 'application/wasm'}.freeze

    def self.ui_dir
      UI_DIRS.find { |dir| File.file?(File.join(dir, 'index.html')) } or
        raise ArgumentError, 'Build the llama.cpp chat UI with rake chat_ui'
    end

    # Requests under the API prefixes go to the engine; the rest are UI files.
    def self.app(engine, ui = ui_dir)
      files = Rack::Files.new(ui)
      lambda do |env|
        path = env['PATH_INFO'].to_s
        next engine.call(env) if OpenAI::ROUTES.any? { |prefix| path == prefix || path.start_with?("#{prefix}/") }
        env = env.merge('PATH_INFO' => "#{path}index.html") if path.end_with?('/')
        status, headers, body = files.call(env)
        type = MIME_TYPES[File.extname(env['PATH_INFO'])]
        headers = headers.merge('content-type' => type) if type && status == 200
        [status, headers, body]
      end
    end

    def self.run(engine, host: '127.0.0.1', port: 8080)
      app = app(engine)
      url_host = host.include?(':') ? "[#{host}]" : host
      Rackup::Handler::WEBrick.run(app, Host: host, Port: port, AccessLog: []) do |server|
        %w[INT TERM].each { |signal| trap(signal) { server.shutdown } }
        warn "Citron chat UI at http://#{url_host}:#{port}/"
      end
    end
  end
end
