require 'json'
require 'uri'
require 'securerandom'
require_relative 'cancelled'

module Citri
  # An OpenAI-compatible Rack application for engines that include it. This
  # module handles routing, JSON, the fields every engine treats alike, SSE
  # framing and timings. The engine provides:
  #
  #   model_id, context_size   the reported model ID and context capacity
  #   properties               engine fields of GET /props
  #   default_seed             the seed of requests without one (nil: random)
  #   max_output_tokens        the output cap of requests without one (nil: none)
  #   prepare(request)         render and tokenize, raising ArgumentError for a
  #                            bad request; returns an object with prompt_tokens
  #   complete(prepared, request, limit, timings) { |field, value| }
  #                            generate, yielding :content, :reasoning_content
  #                            or :tool_calls; returns [finish_reason, cached_tokens]
  #   close
  #
  # complete runs with the slot held, one request at a time, and reports the
  # prompt and each token through timings. Output buffers text for it.
  module OpenAI
    KEEPALIVE_SECONDS = 1
    SAMPLE_FIELDS = %w[temperature reasoning_temperature top_k top_p min_p presence_penalty repetition_penalty].freeze
    ROUTES = %w[/v1 /props /slots /health /tools].freeze
    SLOT = Mutex.new

    # A completion request after the checks common to every engine. sampling
    # holds the request's sampling fields as symbols.
    Request = Struct.new(:chat, :data, :reasoning_budget_tokens, :sampling, :seed, :stops, :cache_key, :reuse, keyword_init: true)

    class Timings
      attr_reader :predicted_n
      # Called with llama.cpp's prompt_progress fields during prefill.
      attr_accessor :on_progress

      def start_prompt(fresh, cached)
        @prompt_n, @cache_n = fresh, cached
        @predicted_n = 0
        @start = clock
        @excluded_prompt = @excluded_decode = 0.0
        @processed = cached
        report_progress
      end

      def advance_prompt(n)
        @processed += n
        report_progress
      end

      def finish_prompt
        @decode_start = clock
        @processed = @cache_n + @prompt_n
        report_progress
      end

      # Runs the block, whose time counts as neither prefill nor decode: an
      # engine's work that is neither, such as moving weights in and out
      # of GPU memory.
      def excluded
        started = clock
        yield
      ensure
        elapsed = clock - started
        if @decode_start
          @excluded_decode += elapsed
        else
          @excluded_prompt += elapsed
        end
      end

      private def report_progress
        @on_progress&.call(total: @cache_n + @prompt_n, cache: @cache_n, processed: @processed,
                           time_ms: (clock - @start - @excluded_prompt).round)
      end

      def record_token
        @predicted_n += 1
        @last_token = clock
      end

      # Speculative decoding: tokens drafted and accepted, as llama-server
      # reports them (draft_n, draft_n_accepted) when it drafts.
      def record_drafts(drafted, accepted)
        @draft_n = (@draft_n || 0) + drafted
        @draft_n_accepted = (@draft_n_accepted || 0) + accepted
      end

      def to_h
        prompt_ms = @prompt_n.positive? ? @decode_start - @start - @excluded_prompt : 0.0
        steps = [@predicted_n - 1, 0].max
        decode_ms = steps.positive? ? @last_token - @decode_start - @excluded_decode : 0.0
        {cache_n: @cache_n, prompt_n: @prompt_n, prompt_ms: prompt_ms,
         prompt_per_token_ms: @prompt_n.positive? ? prompt_ms / @prompt_n : 0.0,
         prompt_per_second: prompt_ms.positive? ? 1000 * @prompt_n / prompt_ms : 0.0,
         predicted_n: @predicted_n, predicted_ms: decode_ms,
         predicted_per_token_ms: steps.positive? ? decode_ms / steps : 0.0,
         predicted_per_second: decode_ms.positive? ? 1000 * steps / decode_ms : 0.0}
          .merge(@draft_n&.positive? ? {draft_n: @draft_n, draft_n_accepted: @draft_n_accepted} : {})
      end

      private def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC, :float_millisecond)
    end

    # Token pieces can split a UTF-8 character or a requested stop sequence.
    # Hold the unfinished suffix until the next token or end of generation.
    class Output
      def initialize(stops, &emit)
        @stops, @emit = stops, emit
        @decoder = Encoding::Converter.new('UTF-8', 'UTF-16LE', invalid: :replace, undef: :replace)
        @pending = +''
      end

      def write(bytes)
        @pending << @decoder.convert(bytes).encode('UTF-8')
        if (at = @stops.filter_map { |s| @pending.index(s) }.min)
          @emit.call(@pending[0,at]) if at.positive?
          return false
        end
        keep = @stops.map do |s|
          [s.size-1, @pending.size].min.downto(1).find { |n| @pending.end_with?(s[0,n]) } || 0
        end.max || 0
        n = @pending.size - keep
        @emit.call(@pending.slice!(0,n)) if n.positive?
        true
      end

      def finish
        @pending << @decoder.finish.encode('UTF-8')
        @emit.call(@pending) unless @pending.empty?
      end
    end

    # Calls observer.call(event, fields) for each completion, on the request's
    # thread while it holds SLOT, so observers must be quick. They only
    # observe: the return value is ignored, and an observer that raises is
    # logged and skipped. Events, with the request's id in fields:
    #   :start    prompt_tokens:, limit:
    #   :progress processed:, total: while the prompt fills; field: (:content,
    #             :reasoning_content or :tool_calls) for each piece of output
    #   :finish   finish: (the finish reason, 'error' or 'disconnect'), usage:
    #             (nil unless it finished), timings: (Timings#to_h, nil if it
    #             failed before the prompt), error: (the exception's class name)
    def observe(&observer)
      (@observers ||= []) << observer
      self
    end

    # The directory of saved sessions (--slot-save-path), or nil.
    attr_accessor :slot_save_path

    # Whether a session file name is one llama-server would accept: no
    # directories, control or reserved characters, or names the file system
    # would change.
    def self.valid_filename?(name)
      return false unless name.is_a?(String) && !name.empty? && name.bytesize <= 255
      name = name.dup.force_encoding(Encoding::UTF_8)
      return false unless name.valid_encoding?
      forbidden = '/\\:*?"<>|'.codepoints + [0xFF0E, 0x2215, 0x2216, 0xFFFD, 0xFEFF]
      return false if name.each_codepoint.any? { |c| c <= 0x1F || c.between?(0x7F, 0x9F) || forbidden.include?(c) }
      !(name.start_with?(' ') || name.end_with?(' ', '.') || name.include?('..'))
    end

    def call(env)
      @openai_created ||= Time.now.to_i
      route = env['PATH_INFO'].to_s
      method = env['REQUEST_METHOD']
      model = {id: model_id, object: 'model', created: @openai_created, owned_by: 'citri'}
      result = case route
               when '/health' then {status: 'ok'}
               when '/props' then {role: 'model', model_alias: model_id, total_slots: 1}.merge(properties)
               when '/tools' then []
               when '/slots' then [{id: 0, is_processing: SLOT.locked?, n_ctx: context_size}]
               when %r{\A/slots/([^/]+)\z} then return slot_action($1, env, method)
               when '/v1/models' then {object: 'list', data: [model]}
               when "/v1/models/#{model_id}" then model
               when '/v1/chat/completions', '/v1/completions'
                 return openai_error(405, 'Use POST') unless method == 'POST'
                 return openai_error(415, 'Expected application/json') unless env['CONTENT_TYPE'].to_s.split(';').first == 'application/json'
                 data = JSON.parse(env['rack.input'].read.to_s)
                 raise ArgumentError, 'expected a JSON object' unless data.is_a?(Hash)
                 # The server has one model, so any model name selects it, as in
                 # llama-server; many clients send a fixed name.
                 return completion(data, route == '/v1/chat/completions', env['HTTP_X_CONVERSATION_ID'])
               else return openai_error(404, 'Unknown endpoint')
               end
      return openai_error(405, 'Use GET') unless %w[GET HEAD].include?(method)
      [200, {'content-type' => 'application/json'}, [JSON.generate(result)]]
    rescue JSON::ParserError
      openai_error(400, 'Invalid JSON')
    rescue ArgumentError => e
      openai_error(400, e.message)
    rescue StandardError => e
      warn "citri: #{e.full_message}"
      openai_error(500, 'Inference failed')
    end

    private

    # llama-server's slot actions: save writes the live session to a file of
    # the session directory, and restore makes a saved one the live session.
    def slot_action(id, env, method)
      return openai_error(405, 'Use POST') unless method == 'POST'
      unless slot_save_path
        return openai_error(501, 'This server does not support slots action. Start it with `--slot-save-path`')
      end
      cache = prompt_cache if respond_to?(:prompt_cache)
      return openai_error(501, 'This engine cannot save sessions') unless cache.respond_to?(:fingerprint)
      return openai_error(400, 'Invalid slot ID') unless id == '0'
      action = URI.decode_www_form(env['QUERY_STRING'].to_s).to_h['action']
      return openai_error(400, 'Invalid action') unless %w[save restore].include?(action)
      data = JSON.parse(env['rack.input'].read.to_s)
      filename = data.is_a?(Hash) && data['filename']
      return openai_error(400, 'Invalid filename') unless OpenAI.valid_filename?(filename)
      path = File.join(slot_save_path, filename)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC, :float_millisecond)
      tokens, bytes = SLOT.synchronize { action == 'save' ? cache.save_session(path) : cache.restore_session(path) }
      ms = Process.clock_gettime(Process::CLOCK_MONOTONIC, :float_millisecond) - started
      result = if action == 'save'
                 {id_slot: 0, filename: filename, n_saved: tokens, n_written: bytes, timings: {save_ms: ms}}
               else
                 {id_slot: 0, filename: filename, n_restored: tokens, n_read: bytes, timings: {restore_ms: ms}}
               end
      [200, {'content-type' => 'application/json'}, [JSON.generate(result)]]
    rescue ArgumentError, SystemCallError => e
      openai_error(400, "Unable to #{action} slot: #{e.message}")
    end

    def openai_error(status, message, code = nil)
      [status, {'content-type' => 'application/json'},
       [JSON.generate(error: {message: message, type: status == 500 ? 'server_error' : 'invalid_request_error', code: code})]]
    end

    def completion(data, chat, conversation_id)
      raise ArgumentError, 'only one choice is supported' unless data.fetch('n',1) == 1
      if data['logprobs'] || (data['logit_bias'] && data['logit_bias'] != {}) || data['echo'] || data['suffix']
        raise ArgumentError, 'log probabilities, logit bias, echo and suffix are unsupported'
      end
      if data['continue_final_message'] || data['add_generation_prompt'] == false
        raise ArgumentError, 'continuing a partial assistant message is unsupported'
      end
      raise ArgumentError, 'only text output is supported' if data['response_format'] && data['response_format'] != {'type'=>'text'}
      raise ArgumentError, 'frequency_penalty is unsupported' unless data.fetch('frequency_penalty',0) == 0
      stream = data.fetch('stream',false)
      raise ArgumentError, 'stream must be boolean' unless [true,false].include?(stream)
      live_timings = data.fetch('timings_per_token', false)
      raise ArgumentError, 'timings_per_token must be boolean' unless [true,false].include?(live_timings)
      progress = data.fetch('return_progress', false)
      raise ArgumentError, 'return_progress must be boolean' unless [true,false].include?(progress)
      options = data.slice(*SAMPLE_FIELDS).transform_keys(&:to_sym)
      options[:repetition_penalty] ||= data['repeat_penalty'] if data.key?('repeat_penalty')
      raise ArgumentError, 'sampling parameters must be numeric' unless options.values.all? { |v| v.is_a?(Numeric) }
      raise ArgumentError, 'top_k must be an integer' if options.key?(:top_k) && !options[:top_k].is_a?(Integer)
      # Without --seed or a seed in the request, each request samples with its own.
      seed = data.fetch('seed') { default_seed || SecureRandom.random_number(1 << 31) }
      raise ArgumentError, 'seed must be an integer' unless seed.is_a?(Integer)
      stops = data['stop'] || []
      stops = [stops] if stops.is_a?(String)
      raise ArgumentError, 'stop expects up to four nonempty strings' unless stops.is_a?(Array) && stops.size <= 4 && stops.all? { |s| s.is_a?(String) && !s.empty? }
      stream_options = data.fetch('stream_options', {})
      raise ArgumentError, 'expected an object for stream_options' unless stream_options.is_a?(Hash)
      cache_key = data.fetch('prompt_cache_key',conversation_id)
      raise ArgumentError, 'prompt_cache_key must be a string' unless cache_key.nil? || cache_key.is_a?(String)
      reuse = data.fetch('cache_prompt',true)
      raise ArgumentError, 'cache_prompt must be boolean' unless [true,false].include?(reuse)
      budget = data.fetch('reasoning_budget_tokens', -1)
      raise ArgumentError, 'reasoning_budget_tokens must be an integer >= -1' unless budget.is_a?(Integer) && budget >= -1
      request = Request.new(chat: chat, data: data, reasoning_budget_tokens: (budget if chat && budget >= 0), sampling: options, seed: seed, stops: stops, cache_key: cache_key, reuse: reuse)

      prepared = prepare(request)
      prompt_tokens = prepared.prompt_tokens
      room = context_size - prompt_tokens
      raise ArgumentError, "prompt has #{prompt_tokens} tokens with a context size of #{context_size}" unless room.positive?
      pre_encode = data['n_predict'] == 0 && !data.key?('max_tokens') && !data.key?('max_completion_tokens')
      limit = data.fetch('max_completion_tokens') { data.fetch('max_tokens') { data.fetch('n_predict', max_output_tokens || room) } }
      limit = room if limit == -1 && !data.key?('max_completion_tokens')
      raise ArgumentError, 'expected a positive integer token limit' unless pre_encode || (limit.is_a?(Integer) && limit.positive?)
      limit = [room, limit].min

      base = {id: "#{chat ? 'chatcmpl' : 'cmpl'}-#{SecureRandom.hex(12)}", model: model_id, created: Time.now.to_i,
              object: chat ? (stream ? 'chat.completion.chunk' : 'chat.completion') : 'text_completion'}
      timings = Timings.new
      id = base[:id]
      generate = proc do |&emit|
        SLOT.synchronize do
          finish, usage, error = 'error', nil, nil
          begin
            notify(:start, id: id, prompt_tokens: prompt_tokens, limit: limit)
            if @observers
              progress_report = timings.on_progress
              timings.on_progress = lambda do |fields|
                progress_report&.call(fields)
                notify(:progress, id: id, processed: fields[:processed], total: fields[:total])
              end
              observed = emit
              emit = lambda do |field, value|
                notify(:progress, id: id, field: field)
                observed.call(field, value)
              end
            end
            reason, cached = complete(prepared, request, limit, timings, &emit)
            stats = timings.to_h
            warn format("citri %s: prefill %d tokens (%.2f tok/s), %d cached; decode %d tokens (%.2f tok/s)",
                        id, stats[:prompt_n], stats[:prompt_per_second], stats[:cache_n],
                        stats[:predicted_n], stats[:predicted_per_second])
            usage = {prompt_tokens: prompt_tokens, prompt_tokens_details: {cached_tokens: cached},
                     completion_tokens: timings.predicted_n, total_tokens: prompt_tokens + timings.predicted_n}
            finish = reason
            [reason, usage, stats]
          rescue Cancelled
            finish = 'disconnect'
            raise
          rescue StandardError => e
            error = e.class.name
            raise
          ensure
            notify(:finish, id: id, finish: finish, usage: usage, timings: (timings.to_h rescue nil), error: error) if @observers
          end
        end
      end
      if stream
        stream_response(base, chat, stream_options['include_usage'], live_timings && timings, generate, progress && timings)
      else
        complete_response(base, chat, generate)
      end
    end

    def notify(event, **fields)
      @observers&.each do |observer|
        observer.call(event, fields)
      rescue StandardError => e
        warn "citri: an observer failed on #{event}: #{e.class}: #{e.message}"
      end
    end

    # A callable body: the server passes it the connection once the headers are sent.
    def stream_response(base, chat, include_usage, live_timings, generate, progress)
      body = proc do |stream|
        lock = Mutex.new
        write = lambda do |data|
          lock.synchronize { stream.write(data) }
        rescue Errno::EPIPE, Errno::ECONNRESET, IOError
          raise Cancelled
        end
        # The chat UI abandons a stream that sends nothing for a few seconds, as
        # while the model loads or a long prompt fills; SSE comments keep it alive.
        stop = Queue.new
        keepalive = Thread.new do
          write.call(": keepalive\n\n") while stop.pop(timeout: KEEPALIVE_SECONDS).nil?
        rescue Cancelled
        end
        send_event = ->(obj) { write.call("data: #{JSON.generate(obj)}\n\n") }
        chunk = lambda do |field, value, finish, stats = nil|
          choice = chat ? {delta: field ? {field=>value} : {}} : {text: value || ''}
          event = base.merge(choices: [choice.merge(index: 0, finish_reason: finish)])
          event[:timings] = stats if stats
          send_event.call(event)
        end
        chunk.call(:role, 'assistant', nil) if chat
        # With return_progress, report prefill progress as llama-server does.
        if progress
          progress.on_progress = lambda do |fields|
            choice = chat ? {delta: {}} : {text: ''}
            send_event.call(base.merge(choices: [choice.merge(index: 0, finish_reason: nil)], prompt_progress: fields))
          end
        end
        begin
          reason, usage, stats = generate.call { |field,value| chunk.call(field, value, nil, live_timings && live_timings.to_h) }
        rescue Cancelled
          raise
        rescue StandardError => e
          warn "citri: #{e.full_message}"
          send_event.call(error: {type: 'server_error', message: 'Inference failed'})
          write.call("data: [DONE]\n\n")
          next
        end
        chunk.call(nil,nil,reason,stats)
        send_event.call(base.merge(choices: [], usage: usage, timings: stats)) if include_usage
        write.call("data: [DONE]\n\n")
      rescue Cancelled
        # The client closed the stream.
      ensure
        stop&.push(true)
        keepalive&.join
        stream.close rescue nil
      end
      [200, {'content-type' => 'text/event-stream', 'cache-control' => 'no-cache'}, body]
    end

    def complete_response(base, chat, generate)
      message = {role: 'assistant', content: +''}
      reason, usage, stats = generate.call do |field,value|
        if field == :tool_calls
          (message[field] ||= []).concat(value.map { |call| call.reject { |key,_| key == :index } })
        else
          (message[field] ||= +'') << value
        end
      end
      message[:content] = nil if message[:tool_calls] && message[:content].empty?
      choice = chat ? {message: message} : {text: message[:content]}
      [200, {'content-type' => 'application/json'},
       [JSON.generate(base.merge(choices: [choice.merge(index: 0, finish_reason: reason)], usage: usage, timings: stats))]]
    end
  end
end
