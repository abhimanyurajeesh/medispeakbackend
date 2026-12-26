require "openssl"
require "socket"
require "websocket/driver"

module Scribe
  # Relays one browser WebSocket to a Vertex AI Live API session. Vertex Live is
  # server-to-server only (the browser cannot send its bearer header and must
  # never hold the service-account token), so this process owns the upstream
  # connection and the browser only ever talks to us.
  #
  # The browser's first frame is its `setup`; only whitelisted keys survive, and
  # the model and audio modalities are forced here. Frames in both directions
  # are otherwise forwarded verbatim: no audio or transcript is stored or logged.
  class LiveRelay
    MAX_SECONDS = 10 * 60
    MAX_CLIENT_FRAME = 512 * 1024
    MAX_UPSTREAM_FRAME = 8 * 1024 * 1024
    READ_CHUNK = 16 * 1024
    CONNECT_TIMEOUT = 10

    SETUP_KEYS = %w[
      generationConfig systemInstruction tools realtimeInputConfig
      sessionResumption contextWindowCompression proactivity
    ].freeze
    CLIENT_MESSAGES = %w[realtimeInput clientContent toolResponse contextUpdate].freeze
    GEMINI_VOICES = %w[Zephyr Puck Charon Kore Fenrir Leda Orus Aoede].freeze

    # What websocket-driver needs from a socket: `write`, plus `env` (server
    # role) or `url` (client role). Writes are serialised across threads. Only
    # ServerPipe has `env`: the driver treats any socket that responds to it as
    # the server side.
    class Pipe
      attr_reader :url

      def initialize(io, url: nil, &on_failure)
        @io = io
        @url = url
        @on_failure = on_failure
        @lock = Mutex.new
      end

      def write(data)
        @lock.synchronize { @io.write(data) }
      rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
        @on_failure&.call
        false
      end

      def close
        @io.close unless @io.closed?
      rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
        nil
      end
    end

    class ServerPipe < Pipe
      attr_reader :env

      def initialize(io, env, &on_failure)
        super(io, &on_failure)
        @env = env
      end
    end

    def initialize(io:, env:, target:, session:, config:)
      @client_io = io
      @env = env
      @target = target
      @session = session
      @config = config
      @lock = Mutex.new
      @pending = []
      @upstream_open = false
      @setup_sent = false
      @closed = false
      @usage = nil
      @started_at = monotonic_now
      @translator = LiveOpenaiTranslator.new(model: @target.model) if @target.respond_to?(:protocol) && @target.protocol == :openai
    end

    def run
      @client_pipe = ServerPipe.new(@client_io, @env) { shutdown }
      @client = WebSocket::Driver.rack(@client_pipe, max_length: MAX_CLIENT_FRAME)
      @client.on(:message) { |event| from_client(text_of(event.data)) }
      @client.on(:close) { shutdown }
      @client.start

      Thread.new { connect_upstream }
      pump(@client_io) { |data| @client.parse(data) }
    rescue StandardError => e
      Rails.logger.error("Live relay failed for session=#{@session.id}: #{e.class}")
    ensure
      shutdown
    end

    private

    def from_client(text)
      message = JSON.parse(text)
      return unless message.is_a?(Hash)

      if @setup_sent
        return unless (message.keys & CLIENT_MESSAGES).any?

        @translator ? @translator.to_upstream(message).each { |frame| forward(frame) } : forward(text)
      elsif message["setup"].is_a?(Hash)
        @setup_sent = true
        if @translator
          @translator.setup(message["setup"]).each { |frame| forward(frame) }
        else
          forward(JSON.generate("setup" => build_setup(message["setup"])))
        end
      else
        reject_client("setup must be the first message")
      end
    rescue JSON::ParserError
      reject_client("invalid JSON")
    end

    def build_setup(requested)
      setup = requested.slice(*SETUP_KEYS)
      generation = setup["generationConfig"].is_a?(Hash) ? setup["generationConfig"] : {}
      setup["generationConfig"] = generation.merge("responseModalities" => [ "AUDIO" ])
      voice = requested["voice"]
      if GEMINI_VOICES.include?(voice)
        setup["generationConfig"]["speechConfig"] = { "voiceConfig" => { "prebuiltVoiceConfig" => { "voiceName" => voice } } }
      end
      setup["model"] = @target.model
      setup["inputAudioTranscription"] = {}
      setup["outputAudioTranscription"] = {}
      setup
    end

    def forward(text)
      @lock.synchronize do
        return @pending << text unless @upstream_open
      end
      @upstream.text(text)
    end

    def reject_client(reason)
      @client.close(reason, 1008)
      shutdown
    end

    def connect_upstream
      tcp = Socket.tcp(@target.host, 443, connect_timeout: CONNECT_TIMEOUT)
      context = OpenSSL::SSL::SSLContext.new
      context.set_params(verify_mode: OpenSSL::SSL::VERIFY_PEER)
      ssl = OpenSSL::SSL::SSLSocket.new(tcp, context)
      ssl.hostname = @target.host
      ssl.sync_close = true
      ssl.connect
      ssl.post_connection_check(@target.host)
      @upstream_io = ssl

      pipe = Pipe.new(ssl, url: "wss://#{@target.host}#{@target.path}") { shutdown }
      @upstream = WebSocket::Driver.client(pipe, max_length: MAX_UPSTREAM_FRAME)
      @upstream.set_header("Authorization", "Bearer #{@target.bearer}")
      @upstream.on(:open) { flush_pending }
      @upstream.on(:message) { |event| from_upstream(text_of(event.data)) }
      @upstream.on(:close) { |event| close_client(event) }
      @upstream.start

      pump(ssl) { |data| @upstream.parse(data) }
    rescue StandardError => e
      Rails.logger.error("Live relay upstream failed for session=#{@session.id}: #{e.class}: #{e.message.truncate(200)} @ #{e.backtrace&.first}")
      close_client(nil)
    ensure
      shutdown
    end

    def flush_pending
      queued = @lock.synchronize do
        @upstream_open = true
        @pending.shift(@pending.size)
      end
      queued.each { |text| @upstream.text(text) }
    end

    def from_upstream(text)
      return from_openai(text) if @translator

      note_usage(text)
      @client.text(text)
    end

    def from_openai(text)
      event = JSON.parse(text)
      return unless event.is_a?(Hash)

      @translator.from_upstream(event).each { |frame| @client.text(frame) }
      @usage = @translator.usage if @translator.usage
      return unless @translator.error

      Rails.logger.error("Live relay OpenAI error session=#{@session.id}: #{@translator.error.slice('type', 'code', 'message').to_json.truncate(300)}")
      @client.close("upstream error", 1011)
      shutdown
    rescue JSON::ParserError
      nil
    end

    # Vertex reports cumulative session token counts; the last report wins.
    def note_usage(text)
      return unless text.include?("usageMetadata")

      meta = JSON.parse(text)["usageMetadata"]
      @usage = meta if meta.is_a?(Hash)
    rescue JSON::ParserError
      nil
    end

    def close_client(event)
      code = event&.code.to_i
      Rails.logger.info("Live relay upstream closed session=#{@session.id} code=#{code} reason=#{event&.reason.to_s.truncate(200)}")
      @client.close(event&.reason.to_s, [ 1000, 1001 ].include?(code) ? 1000 : 1011) unless @closed
    rescue StandardError
      nil
    end

    # Reads until EOF, close, or the session cap. Non-blocking so the cap holds
    # even when the peer is silent.
    def pump(io)
      until @closed
        return if monotonic_now - @started_at > MAX_SECONDS

        data = io.read_nonblock(READ_CHUNK, exception: false)
        case data
        when nil then return
        when :wait_readable, :wait_writable then IO.select([ io.to_io ], nil, nil, 1)
        else yield data
        end
      end
    rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
      nil
    end

    def shutdown
      first = @lock.synchronize { !@closed && (@closed = true) }
      return unless first

      begin
        @upstream&.close
      rescue StandardError
        nil
      end
      @client_pipe&.close
      @upstream_io&.close unless @upstream_io&.closed?
      record_usage
    end

    def record_usage
      return unless @usage

      Rails.application.executor.wrap do
        # Re-read: this thread outlives the request, so a dev reload can leave the
        # request's record instances pointing at replaced model classes.
        session = ScribeSession.find_by(id: @session.id)
        next unless session

        usage = Llm::Usage.new(
          input_tokens: @usage["promptTokenCount"],
          output_tokens: @usage["responseTokenCount"] || @usage["candidatesTokenCount"],
          audio_seconds: (monotonic_now - @started_at).round
        )
        result = Llm::Result.new(
          model: @config.api_model_id,
          provider: @config.provider_name || @config.provider_kind.to_s,
          usage: usage
        )
        event = Metering::UsageRecorder.record(
          account: session.account,
          function: :live,
          result: result,
          api_token: session.api_token,
          scribe_session: session,
          dedupe_key: "#{session.id}:live:#{SecureRandom.hex(8)}"
        )
        Metering::QuotaGuard.deduct!(event)
      end
    rescue StandardError => e
      Rails.logger.error("Live metering failed for session=#{@session.id}: #{e.class}: #{e.message}")
    end

    # Text frames arrive as a String; binary frames (Vertex sends its JSON this
    # way) as an array of bytes.
    def text_of(data)
      data.is_a?(Array) ? data.pack("C*").force_encoding(Encoding::UTF_8) : data.to_s
    end

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
