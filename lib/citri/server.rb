require 'ipaddr'
require 'rack'
require 'rackup'
require_relative 'open_ai'

module Citri
  # Serves an engine over HTTP, with the llama.cpp chat UI at /.
  module Server
    ROOT = File.expand_path('../..', __dir__)
    UI_DIRS = %w[deps/llama.cpp/ui/apps/chat/dist build/citri-ui/dist].map { |p| File.join(ROOT, p) }.freeze
    MIME_TYPES = {'.webmanifest' => 'application/manifest+json', '.mjs' => 'application/javascript', '.wasm' => 'application/wasm'}.freeze

    def self.ui_dir
      UI_DIRS.find { |dir| File.file?(File.join(dir, 'index.html')) } or
        raise ArgumentError, 'Build the llama.cpp chat UI with rake chat_ui'
    end

    def self.loopback?(host)
      return true if /\Alocalhost\.?\z/i.match?(host)
      IPAddr.new(host).native.loopback?
    rescue IPAddr::InvalidAddressError
      false
    end

    # Check the original Host before dispatching to either the API or the UI.
    # Never resolve a client-supplied name or trust a forwarded host here.
    def self.local_authority?(value)
      match = /\A(?:([0-9.]+|localhost\.?)|\[([0-9a-f]*:[0-9a-f:.]*)\])(?::([0-9]{1,5}))?\z/i.match(value.to_s.b)
      return false unless match
      name, ipv6, port = match.captures
      (!port || port.to_i.between?(1, 65535)) && loopback?(name || ipv6)
    end

    # Why a request to a loopback listener was refused, for the client and the log.
    def self.refused_host(value)
      request = value ? "Host #{value.to_s[0, 200].inspect}" : 'A request without Host'
      "#{request} refused: this server answers only requests sent to \"http://localhost\" or loopback addresses, " \
        'e.g., "http://127.0.0.1"'
    end

    # Requests under the API prefixes go to the engine; the rest are UI files.
    def self.app(engine, ui = ui_dir, host: nil)
      files = Rack::Files.new(ui)
      local = host && loopback?(host)
      lambda do |env|
        if local && !local_authority?(env['HTTP_HOST'])
          message = refused_host(env['HTTP_HOST'])
          warn "citri: #{message}"
          next [400, {'content-type' => 'text/plain'}, ["#{message}\n"]]
        end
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
      app = app(engine, host: host)
      url_host = host.include?(':') ? "[#{host}]" : host
      Rackup::Handler::WEBrick.run(app, Host: host, Port: port, AccessLog: []) do |server|
        %w[INT TERM].each { |signal| trap(signal) { server.shutdown } }
        warn "Citri chat UI at http://#{url_host}:#{port}/"
      end
    end
  end
end
