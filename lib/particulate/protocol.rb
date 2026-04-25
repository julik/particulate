# frozen_string_literal: true

require "digest"
require "securerandom"

module Particulate
  # Wire-level constants and helpers for the application/http-in-multipart/mixed
  # protocol shared by client and server.
  module Protocol
    CRLF = "\r\n"
    APPLICATION_HTTP = "application/http"
    MULTIPART_MIXED = "multipart/mixed"
    BINARY = "binary"

    # Matches the trailing +index inside a Content-ID, on either side. The
    # request side is "<uuid+N>"; the response side is "<response-uuid+N>".
    # We only care about the integer that follows the final "+".
    CONTENT_ID_INDEX_RE = /\+(\d+)>?\s*\z/

    module_function

    # Boundary generation, matching Google's google-apis-core: 40 hex chars
    # derived from 8 random bytes through SHA1 — collision-safe and trivially
    # escape-free (no quoting needed in Content-Type parameters).
    def generate_boundary
      Digest::SHA1.hexdigest(SecureRandom.random_bytes(8))
    end

    def generate_base_uuid
      SecureRandom.uuid
    end

    # Format a request-side Content-ID. The angle brackets and the "+index"
    # suffix are both load-bearing: clients use the index to correlate the
    # response back to the originating call.
    def format_request_content_id(base_uuid, index)
      "<#{base_uuid}+#{index}>"
    end

    # Format a response-side Content-ID. Mirrors what google-apis-core emits.
    def format_response_content_id(base_uuid, index)
      "<response-#{base_uuid}+#{index}>"
    end

    # Extract the trailing index from any Content-ID we recognise. Returns
    # nil if the header is missing or unrecognised — callers fall back to
    # positional ordering in that case (also matching Google's parser).
    def parse_content_id_index(value)
      return nil if value.nil?

      m = CONTENT_ID_INDEX_RE.match(value)
      m && Integer(m[1], 10)
    end

    # Parse a Content-Type header value, returning [media_type, params_hash].
    # Lowercases the media type and parameter names. Handles quoted values.
    def parse_content_type(value)
      return [nil, {}] if value.nil? || value.empty?

      parts = value.split(";").map(&:strip)
      media_type = parts.shift.downcase
      params = {}
      parts.each do |segment|
        name, raw = segment.split("=", 2)
        next if name.nil? || raw.nil?

        key = name.strip.downcase
        val = raw.strip
        if val.start_with?('"') && val.end_with?('"')
          val = val[1..-2].gsub(/\\(.)/, '\1')
        end
        params[key] = val
      end
      [media_type, params]
    end

    # Pull the boundary out of a Content-Type header value.
    def extract_boundary(content_type)
      _, params = parse_content_type(content_type)
      params["boundary"]
    end
  end
end
