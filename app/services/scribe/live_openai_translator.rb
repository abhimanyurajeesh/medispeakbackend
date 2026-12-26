require "base64"

module Scribe
  # Speaks OpenAI's Realtime API upstream while the browser keeps speaking the
  # Gemini Live shape it already knows (setup / realtimeInput / toolResponse in,
  # setupComplete / serverContent / toolCall out), so the client needs no second
  # protocol. Replies are text only: the client never plays audio.
  #
  # Pure translation: it holds a little turn state, no I/O.
  class LiveOpenaiTranslator
    INPUT_RATE = 16_000
    OPENAI_RATE = 24_000
    TRANSCRIPTION_MODEL = "gpt-4o-mini-transcribe".freeze
    VOICE = "marin".freeze
    VOICES = %w[alloy ash ballad coral echo sage shimmer verse marin cedar].freeze

    attr_reader :usage, :error

    def initialize(model:)
      @model = model
      @usage = nil
      @error = nil
      @responding = false
      @call_in_response = false
      @streamed_items = {}
    end

    # The browser's `setup` -> frames for OpenAI.
    def setup(requested)
      speak = requested["speakReplies"] == true
      session = {
        "type" => "realtime",
        "model" => @model,
        "output_modalities" => [ speak ? "audio" : "text" ],
        "audio" => {
          "input" => {
            "format" => { "type" => "audio/pcm", "rate" => OPENAI_RATE },
            "transcription" => transcription_config(requested),
            "turn_detection" => { "type" => "server_vad", "create_response" => true, "interrupt_response" => true }
          }
        },
        "tool_choice" => "auto"
      }
      if speak
        session["audio"]["output"] = { "format" => { "type" => "audio/pcm", "rate" => OPENAI_RATE }, "voice" => (VOICES.include?(requested["voice"]) ? requested["voice"] : VOICE) }
      end
      instructions = instructions_of(requested)
      session["instructions"] = instructions if instructions.present?
      tools = tools_of(requested)
      session["tools"] = tools if tools.any?
      [ frame("type" => "session.update", "session" => session) ]
    end

    # A browser message after `setup` -> frames for OpenAI.
    def to_upstream(message)
      frames = []
      audio = message.dig("realtimeInput", "audio")
      frames << frame("type" => "input_audio_buffer.append", "audio" => resample(audio["data"])) if audio.is_a?(Hash) && audio["data"].present?

      text = message.dig("realtimeInput", "text")
      if text.is_a?(String) && text.present?
        frames << frame(
          "type" => "conversation.item.create",
          "item" => { "type" => "message", "role" => "user", "content" => [ { "type" => "input_text", "text" => text } ] }
        )
        frames << frame("type" => "response.create")
      end
      responses = message.dig("toolResponse", "functionResponses")
      if responses.is_a?(Array) && responses.any?
        responses.each do |response|
          frames << frame(
            "type" => "conversation.item.create",
            "item" => {
              "type" => "function_call_output",
              "call_id" => response["id"].to_s,
              "output" => JSON.generate(response["response"] || {})
            }
          )
        end
        frames << frame("type" => "response.create")
      end
      frames
    end

    # An OpenAI event -> frames for the browser.
    def from_upstream(event)
      case event["type"]
      when "session.updated"
        [ frame("setupComplete" => {}) ]
      when "conversation.item.input_audio_transcription.delta"
        @streamed_items[event["item_id"]] = true
        content("inputTranscription" => { "text" => event["delta"].to_s })
      when "conversation.item.input_audio_transcription.completed"
        streamed = @streamed_items.delete(event["item_id"])
        streamed ? [] : content("inputTranscription" => { "text" => event["transcript"].to_s })
      when "input_audio_buffer.speech_started"
        @responding ? content("interrupted" => true) : []
      when "response.created"
        @responding = true
        @call_in_response = false
        []
      when "response.output_text.delta", "response.text.delta", "response.output_audio_transcript.delta"
        content("outputTranscription" => { "text" => event["delta"].to_s })
      when "response.output_audio.delta", "response.audio.delta"
        content("modelTurn" => { "parts" => [ { "inlineData" => { "mimeType" => "audio/pcm;rate=#{OPENAI_RATE}", "data" => event["delta"].to_s } } ] })
      when "response.function_call_arguments.done"
        @call_in_response = true
        [ frame("toolCall" => { "functionCalls" => [ { "id" => event["call_id"].to_s, "name" => event["name"].to_s, "args" => parse_args(event["arguments"]) } ] }) ]
      when "response.done"
        @responding = false
        note_usage(event.dig("response", "usage"))
        @call_in_response ? [] : content("turnComplete" => true)
      when "error"
        @error = event["error"].is_a?(Hash) ? event["error"] : { "message" => event.to_s }
        []
      else
        []
      end
    end

    private

    def frame(hash)
      JSON.generate(hash)
    end

    # The language picked in Filly's menu helps the transcriber; OpenAI takes two-letter codes only.
    def transcription_config(requested)
      config = { "model" => TRANSCRIPTION_MODEL }
      language = requested["inputLanguage"].to_s
      config["language"] = language if language.match?(/\A[a-z]{2}\z/)
      config
    end

    def content(hash)
      [ frame("serverContent" => hash) ]
    end

    def instructions_of(requested)
      Array(requested.dig("systemInstruction", "parts")).filter_map { |part| part["text"] if part.is_a?(Hash) }.join("\n")
    end

    def tools_of(requested)
      Array(requested["tools"]).flat_map do |tool|
        Array(tool["functionDeclarations"]).map do |declaration|
          {
            "type" => "function",
            "name" => declaration["name"],
            "description" => declaration["description"].to_s,
            "parameters" => lower_types(declaration["parameters"] || { "type" => "OBJECT", "properties" => {} })
          }
        end
      end
    end

    # Gemini writes schema types in capitals (OBJECT, INTEGER); JSON Schema wants lower case.
    def lower_types(node)
      case node
      when Hash then node.to_h { |key, value| [ key, key == "type" && value.is_a?(String) ? value.downcase : lower_types(value) ] }
      when Array then node.map { |value| lower_types(value) }
      else node
      end
    end

    def parse_args(arguments)
      parsed = JSON.parse(arguments.to_s)
      parsed.is_a?(Hash) ? parsed : {}
    rescue JSON::ParserError
      {}
    end

    # The browser streams 16 kHz PCM16; OpenAI wants 24 kHz. Linear interpolation.
    def resample(base64)
      samples = Base64.decode64(base64).unpack("s<*")
      return base64 if samples.empty?

      out = Array.new(samples.size * OPENAI_RATE / INPUT_RATE) do |index|
        position = index.to_f * INPUT_RATE / OPENAI_RATE
        low = position.floor
        high = [ low + 1, samples.size - 1 ].min
        (samples[low] + (samples[high] - samples[low]) * (position - low)).round
      end
      Base64.strict_encode64(out.pack("s<*"))
    end

    # OpenAI reports usage per response; the relay meters in Gemini's names, summed.
    def note_usage(usage)
      return unless usage.is_a?(Hash)

      @usage ||= { "promptTokenCount" => 0, "responseTokenCount" => 0 }
      @usage["promptTokenCount"] += usage["input_tokens"].to_i
      @usage["responseTokenCount"] += usage["output_tokens"].to_i
    end
  end
end
