# frozen_string_literal: true

module Particulate
  class Server
    # Translate an outer Rack env + a parsed embedded request into the inner
    # Rack env that gets handed to the mounted app.
    #
    # The inner env must look like a real, independent Rack request to its
    # handler — same connection metadata (SERVER_*, REMOTE_ADDR, scheme),
    # but its own method, path, headers, and body. The outer multipart
    # body and Content-Type get stripped so they don't leak through.
    class EnvBuilder
      AUTH_MODES = %i[inherit strict ignore].freeze

      # Outer keys we pass through verbatim. These describe the connection
      # and the runtime; they don't change per inner call.
      INHERITED_KEYS = %w[
        SERVER_NAME
        SERVER_PORT
        SERVER_PROTOCOL
        SERVER_SOFTWARE
        HTTPS
        REMOTE_ADDR
        REMOTE_HOST
        REMOTE_USER
        rack.url_scheme
        rack.logger
        rack.errors
        rack.multithread
        rack.multiprocess
        rack.run_once
      ].freeze

      def initialize(auth_inheritance: :inherit)
        unless AUTH_MODES.include?(auth_inheritance)
          raise ArgumentError, "auth_inheritance must be one of #{AUTH_MODES.inspect}"
        end
        @auth_inheritance = auth_inheritance
      end

      # @param outer_env [Hash] the env Rack handed our Server
      # @param request [HttpMessage::Request] the parsed embedded request
      # @return [Hash] the env to hand the inner app
      def build(outer_env, request)
        inner = {}

        INHERITED_KEYS.each do |k|
          inner[k] = outer_env[k] if outer_env.key?(k)
        end

        # The inner app is mounted fresh at root regardless of where /batch
        # lives. SCRIPT_NAME stays empty; PATH_INFO is the inner target.
        inner["SCRIPT_NAME"] = ""
        inner["REQUEST_METHOD"] = request.method
        inner["PATH_INFO"] = request.path
        inner["QUERY_STRING"] = request.query
        inner["REQUEST_URI"] = request.request_target
        inner["REQUEST_PATH"] = request.path
        inner["SERVER_PROTOCOL"] ||= request.version

        # Per-call headers become HTTP_* keys, with the two specially-named
        # ones (Content-Type, Content-Length) hoisted to top-level keys per
        # Rack convention.
        request.headers.each do |name, value|
          assign_header(inner, name, value)
        end

        apply_auth_inheritance(inner, outer_env)

        inner["rack.input"] = StringIO.new(request.body.to_s.b)
        inner["rack.input"].set_encoding(Encoding::ASCII_8BIT)
        inner["rack.hijack?"] = false

        inner
      end

      private

      def assign_header(inner, name, value)
        upper = name.upcase.tr("-", "_")
        case upper
        when "CONTENT_TYPE"   then inner["CONTENT_TYPE"] = value
        when "CONTENT_LENGTH" then inner["CONTENT_LENGTH"] = value
        else
          # Append to existing if the inner request supplied the same
          # header twice (rare but legal for Cookie, etc.). Rack
          # convention is comma-joined.
          key = "HTTP_#{upper}"
          inner[key] = inner.key?(key) ? "#{inner[key]}, #{value}" : value
        end
      end

      def apply_auth_inheritance(inner, outer_env)
        case @auth_inheritance
        when :ignore
          inner.delete("HTTP_AUTHORIZATION")
        when :strict
          # Inner takes precedence; if missing, leave it missing.
        when :inherit
          inner["HTTP_AUTHORIZATION"] ||= outer_env["HTTP_AUTHORIZATION"] if outer_env["HTTP_AUTHORIZATION"]
        end
      end
    end
  end
end
