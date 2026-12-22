module Citri
  # The citri command. Launcher options select and serve an engine; every
  # other option becomes a keyword argument of the engine's constructor, as in
  # Plack::Runner: --name VALUE and --name=VALUE give name: "VALUE",
  # --enable-name and --disable-name give name: true and false.
  module Launcher
    NAME = %r{\A[A-Z][A-Za-z0-9_]*(?:/[A-Z][A-Za-z0-9_]*)*\z}
    ENDPOINT = /\A(?:[0-9]+|(?:[\w.-]+|\[[^\[\]\s]+\]):[0-9]+)\z/

    USAGE = <<~TEXT
      Usage: citri -e ENGINE [engine options] < PROMPT.txt
             citri -e ENGINE --listen [PORT|HOST:PORT] [engine options]
             citri -e ENGINE --help

      Launcher options:
          -e, --engine NAME        Engine to load, such as Qwen4/RX7900XTX
          -I DIR                   Add DIR to the load path (repeatable), e.g. an engine's lib
              --slot-save-path DIR Save and restore sessions in DIR (POST /slots/0?action=save|restore)
              --listen [ENDPOINT]  Serve HTTP on PORT or HOST:PORT (default 127.0.0.1:8080)
          -h, --help               Show this help, with the engine's options when -e is given
          -m SPEC                  Short for --model SPEC

      Without --listen, the prompt on stdin is sent as one user message; the
      answer goes to stdout and any reasoning to stderr.
    TEXT

    module_function

    def load_engine(name)
      raise ArgumentError, "invalid engine name: #{name}" unless NAME.match?(name)
      require "citri/engine/#{name.downcase}"
      Engine.const_get(name.gsub('/', '::'), false)
    end

    # Returns [launcher options, engine keyword arguments].
    def parse(argv)
      argv = argv.dup
      launcher = {includes: []}
      options = {}
      take = lambda do |flag|
        raise ArgumentError, "#{flag} needs a value" if argv.empty?
        argv.shift
      end
      until argv.empty?
        arg = argv.shift
        case arg
        when '-e', '--engine' then launcher[:engine] = take.call(arg)
        when /\A-e(.+)\z/, /\A--engine=(.*)\z/ then launcher[:engine] = $1
        when '-I' then launcher[:includes] << take.call(arg)
        when /\A-I(.+)\z/ then launcher[:includes] << $1
        when '-h', '--help' then launcher[:help] = true
        when '--listen' then launcher[:listen] = ENDPOINT.match?(argv.first.to_s) ? argv.shift : true
        when /\A--listen=(.*)\z/ then launcher[:listen] = $1
        when '--slot-save-path' then launcher[:slot_save_path] = take.call(arg)
        when /\A--slot-save-path=(.*)\z/ then launcher[:slot_save_path] = $1
        when '-m' then options[:model] = take.call(arg)
        when /\A-m(.+)\z/ then options[:model] = $1
        when /\A--([a-z0-9][a-z0-9-]*)=(.*)\z/m then options[$1.tr('-', '_').to_sym] = $2
        when /\A--(enable|disable)-([a-z0-9][a-z0-9-]*)\z/ then options[$2.tr('-', '_').to_sym] = $1 == 'enable'
        when /\A--([a-z0-9][a-z0-9-]*)\z/ then options[$1.tr('-', '_').to_sym] = take.call(arg)
        else raise ArgumentError, "unexpected argument: #{arg}"
        end
      end
      [launcher, options]
    end

    def endpoint(value)
      return ['127.0.0.1', 8080] if value == true
      host, port = value.match?(/\A[0-9]+\z/) ? ['127.0.0.1', value] : value.match(/\A(.+):([0-9]+)\z/)&.captures
      raise ArgumentError, 'expected PORT or HOST:PORT (use [IPv6]:PORT for IPv6)' unless host && ENDPOINT.match?(value)
      port = port.to_i
      raise ArgumentError, 'port must be between 1 and 65535' unless port.between?(1, 65535)
      [host.delete_prefix('[').delete_suffix(']'), port]
    end

    def help(klass)
      text = USAGE.dup
      return text unless klass.respond_to?(:valid_options)
      text << "\nOptions of #{klass.name.delete_prefix('Citri::Engine::').gsub('::', '/')}:\n"
      width = klass.valid_options.keys.map(&:size).max
      klass.valid_options.each { |name, description| text << format("    %-*s  %s\n", width, name, description) }
      text
    end

    def main(argv)
      launcher, options = parse(argv)
      $LOAD_PATH.unshift(*launcher[:includes].map { |dir| File.expand_path(dir) })
      unless launcher[:engine]
        return puts(USAGE) if launcher[:help]
        abort "citri: select an engine with -e NAME\n\n#{USAGE}"
      end
      klass = load_engine(launcher[:engine])
      return puts(help(klass)) if launcher[:help]
      host, port = endpoint(launcher[:listen]) if launcher[:listen]
      if (dir = launcher[:slot_save_path]) && !File.directory?(dir)
        raise ArgumentError, "--slot-save-path #{dir} is not a directory"
      end
      engine = klass.new(**options)
      engine.slot_save_path = File.expand_path(dir) if dir
      if launcher[:listen]
        require_relative 'server'
        Server.run(engine, host: host, port: port)
      else
        complete_stdin(engine)
      end
    rescue LoadError => e
      abort "citri: cannot load engine #{launcher[:engine]} (#{e.message}); install its gem or add its lib with -I"
    rescue ArgumentError => e
      abort "citri: #{e.message}"
    rescue Interrupt
      exit 130
    ensure
      engine&.close
    end

    def complete_stdin(engine)
      require_relative 'local_client'
      prompt = $stdin.binmode.read.force_encoding('UTF-8')
      request = {messages: [{role: 'user', content: prompt}], stream: true}
      LocalClient.new(engine).post('/v1/chat/completions', request) do |event|
        abort "citri: #{event.dig('error', 'message')}" if event['error']
        delta = event.dig('choices', 0, 'delta') || {}
        $stderr.write(delta['reasoning_content']) if delta['reasoning_content']
        $stdout.write(delta['content']) if delta['content']
        $stdout.flush
      end
      $stdout.puts
    rescue LocalClient::Error => e
      abort "citri: #{e.message}"
    end
  end
end
