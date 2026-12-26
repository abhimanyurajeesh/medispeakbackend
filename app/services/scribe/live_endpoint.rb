require "websocket/driver"

module Scribe
  # Rack endpoint for GET /api/v2/scribe_sessions/:id/live. Authenticates with a
  # scoped session token passed as `?token=` (browsers cannot set an
  # Authorization header on a WebSocket; the param is filtered from the logs),
  # then hands the hijacked socket to Scribe::LiveRelay.
  class LiveEndpoint
    HIJACKED = [ -1, {}, [] ].freeze

    def self.call(env)
      new(env).call
    end

    def initialize(env)
      @env = env
    end

    def call
      return error(426, "upgrade_required", "A WebSocket connection is required") unless WebSocket::Driver.websocket?(@env)

      request = ActionDispatch::Request.new(@env)
      claims = Scribe::SessionToken.verify(request.query_parameters["token"])
      session_id = @env.dig("action_dispatch.request.path_parameters", :id).to_s
      return error(401, "unauthorized", "Invalid or expired token") unless claims && claims["sid"].to_s == session_id

      session = ScribeSession.find_by(id: session_id)
      return error(404, "session_not_found", "Scribe session not found") unless session
      return error(410, "session_expired", "Scribe session expired") if session.expired?

      config = Llm::ConfigResolver.call(function: :live, account: session.account)
      adapter = config && Llm::Registry.adapter_for(config)
      unless adapter.respond_to?(:live_target)
        return error(503, "live_unavailable", "Live voice is not configured")
      end

      target = adapter.live_target
      io = @env["rack.hijack"].call
      Thread.new { LiveRelay.new(io: io, env: @env, target: target, session: session, config: config).run }
      HIJACKED
    rescue Llm::Error => e
      Rails.logger.error("Live endpoint failed for session=#{session_id}: #{e.class}: #{e.message}")
      error(503, "live_unavailable", "Live voice is not available")
    end

    private

    def error(status, code, message)
      body = JSON.generate(error: { code: code, message: message })
      [ status, { "Content-Type" => "application/json" }, [ body ] ]
    end
  end
end
