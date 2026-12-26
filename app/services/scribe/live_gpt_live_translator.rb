module Scribe
  # Speaks OpenAI's GPT-Live API (gpt-live-*) upstream while the browser keeps
  # speaking the Gemini Live shape it already knows. GPT-Live is a voice model
  # that delegates work to a backend model: here a Responses backend holds
  # Filly's instructions and tools, the tool calls come back through the nested
  # `response.event` envelope, and the browser runs them as it does for any
  # other live model.
  #
  # GPT-Live marks no end of turn, so the relay calls `turn_complete_frame`
  # after the model has been quiet for a moment.
  class LiveGptLiveTranslator < LiveOpenaiTranslator
    VOICE = "marin".freeze
    # Tool calls the backend may make for one thing the clinician said, before it is told to stop.
    MAX_STEPS = 10
    LANGUAGE_RULE = /Always reply in [A-Za-z' ()-]+, whatever language the clinician speaks, and never switch/

    attr_reader :turn_open

    def initialize(model:, backend_model:)
      super(model: model)
      @backend_model = backend_model
      @seen_calls = {}
      @turn_open = false
      @steps = 0
      @outbox = []
    end

    # Frames the translator itself sends upstream, such as refusing a runaway tool loop.
    def take_outbox
      @outbox.shift(@outbox.size)
    end

    def setup(requested)
      instructions = instructions_of(requested)
      tools = tools_of(requested)
      responses = {
        "model" => @backend_model,
        "instructions" => "#{instructions}\nYou are the backend of a voice assistant: do the work with the tools, then answer with the result or your question in a few words.",
        "tool_choice" => "auto",
        "parallel_tool_calls" => false
      }
      responses["tools"] = tools if tools.any?

      [ frame(
        "type" => "session.start",
        "event_id" => "start",
        "session" => {
          "model" => @model,
          "instructions" => voice_prompt(instructions),
          "audio" => { "format" => { "type" => "audio/pcm", "rate" => OPENAI_RATE }, "output" => { "voice" => VOICE } },
          "delegation" => { "type" => "responses", "responses" => responses }
        }
      ) ]
    end

    def to_upstream(message)
      frames = []
      audio = message.dig("realtimeInput", "audio")
      frames << frame("type" => "session.input_audio.append", "audio" => resample(audio["data"])) if audio.is_a?(Hash) && audio["data"].present?

      responses = message.dig("toolResponse", "functionResponses")
      if responses.is_a?(Array) && responses.any?
        responses.each do |response|
          frames << frame(
            "type" => "response.item.create",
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

    def from_upstream(event)
      case event["type"]
      when "session.started"
        [ frame("setupComplete" => {}) ]
      when "session.input_transcript.delta"
        @steps = 0
        content("inputTranscription" => { "text" => event["delta"].to_s })
      when "session.output_transcript.delta"
        @turn_open = true
        # The marker keeps the browser's idle timer awake; the audio itself is never sent.
        content(
          "outputTranscription" => { "text" => event["delta"].to_s },
          "modelTurn" => { "parts" => [ { "inlineData" => { "data" => "." } } ] }
        )
      when "response.event"
        from_backend(event["event"])
      when "error"
        @error = event["error"].is_a?(Hash) ? event["error"] : { "message" => event.to_s }
        []
      else
        []
      end
    end

    def turn_complete_frame
      @turn_open = false
      frame("serverContent" => { "turnComplete" => true })
    end

    private

    # The voice model speaks only what the clinician needs; the backend does the work.
    def voice_prompt(instructions)
      language = instructions[LANGUAGE_RULE]
      [
        "You are Filly, the voice of an assistant built into a hospital information system. Hand every request to the backend, which works the screen with tools.",
        "Be brief: a few words. After an action the clinician can see on screen (opening a page, clicking, scrolling, typing, moving), say nothing.",
        "Speak only answers, questions for the clinician, and problems. Never say something is done unless the backend says so.",
        "Do not acknowledge a request out loud (\"Okay\", \"Sure\", \"On it\") before the backend has answered, and never repeat a goodbye.",
        (language ? "#{language}." : nil)
      ].compact.join(" ")
    end

    # Answers a tool call without running it, telling the backend to stop and report.
    def stop_runaway(call_id)
      @outbox << frame(
        "type" => "response.item.create",
        "item" => {
          "type" => "function_call_output",
          "call_id" => call_id,
          "output" => JSON.generate("ok" => false, "result" => "too_many_steps", "hint" => "Stop here. Tell the clinician in a few words what you did and what is left, and wait for them.")
        }
      )
      @outbox << frame("type" => "response.create")
      []
    end

    def from_backend(nested)
      return [] unless nested.is_a?(Hash)

      case nested["type"]
      when "response.output_item.done"
        item = nested["item"]
        return [] unless item.is_a?(Hash) && item["type"] == "function_call"

        call_id = item["call_id"].to_s
        return [] if @seen_calls[call_id]

        @seen_calls[call_id] = true
        @steps += 1
        return stop_runaway(call_id) if @steps > MAX_STEPS

        [ frame("toolCall" => { "functionCalls" => [ { "id" => call_id, "name" => item["name"].to_s, "args" => parse_args(item["arguments"]) } ] }) ]
      when "response.completed", "response.done"
        note_usage(nested.dig("response", "usage"))
        []
      else
        []
      end
    end
  end
end
