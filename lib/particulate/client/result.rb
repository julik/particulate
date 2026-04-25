# frozen_string_literal: true

require "json"

module Particulate
  class Client
    # The decoded inner response for a single Call.
    class Result
      attr_reader :status, :headers, :body, :call

      def initialize(status:, headers:, body:, call:)
        @status = status
        @headers = headers
        @body = body
        @call = call
      end

      def ok?
        (200..299).cover?(@status)
      end

      def json
        @json ||= JSON.parse(@body)
      end

      def header(name)
        @headers.get(name)
      end
    end
  end
end
