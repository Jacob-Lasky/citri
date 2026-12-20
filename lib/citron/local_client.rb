require 'json'
require 'rack'
require 'rack/mock_request'

module Citron
  # Calls a Rack engine in process, with the same JSON and server-sent events
  # a remote client would read, but no socket.
  class LocalClient
    class Error < StandardError; end

    # Bytes arrive in arbitrary pieces; yield each complete event's data.
    class EventParser
      def initialize(&event)
        @event, @buffer = event, +''.b
      end

      def write(bytes)
        @buffer << bytes.b
        while (at = @buffer.index("\n\n"))
          block = @buffer.slice!(0, at+2).force_encoding('UTF-8')
          data = block.lines.filter_map { |line| line.chomp.delete_prefix('data:').delete_prefix(' ') if line.start_with?('data:') }
          @event.call(data.join("\n")) unless data.empty?
        end
        bytes.bytesize
      end
      alias << write

      def close; end
      def flush = self
    end

    def initialize(app)
      @app = app
    end

    # Yields each decoded event of a streamed request; returns the JSON
    # document of a buffered one.
    def post(path, request)
      env = Rack::MockRequest.env_for(path, method: 'POST', input: JSON.generate(request), 'CONTENT_TYPE' => 'application/json')
      status, _headers, body = @app.call(env)
      unless status == 200
        text = +''
        body.each { |s| text << s }
        body.close if body.respond_to?(:close)
        raise Error, JSON.parse(text).dig('error', 'message') || "status #{status}"
      end
      unless block_given?
        text = +''
        body.each { |s| text << s }
        body.close if body.respond_to?(:close)
        return JSON.parse(text)
      end
      parser = EventParser.new { |data| yield JSON.parse(data) unless data == '[DONE]' }
      begin
        if body.respond_to?(:each)
          body.each { |s| parser.write(s) }
        else
          body.call(parser)
        end
      ensure
        body.close if body.respond_to?(:close)
      end
      nil
    end
  end
end
