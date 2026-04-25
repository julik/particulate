# frozen_string_literal: true

module Particulate
  class Client
    # Builder yielded to Client#batch. Each verb method appends a Call to
    # the batch and returns it; the caller can attach a callback after
    # the fact, or pass one inline. The block-form sugar in Client#batch
    # is the common case.
    class Batch
      attr_reader :calls

      def initialize(default_headers: {})
        @calls = []
        @default_headers = default_headers
      end

      def get(target, headers: nil, &block)
        add("GET", target, headers: headers, body: nil, &block)
      end

      def head(target, headers: nil, &block)
        add("HEAD", target, headers: headers, body: nil, &block)
      end

      def delete(target, headers: nil, &block)
        add("DELETE", target, headers: headers, body: nil, &block)
      end

      def post(target, headers: nil, body: nil, json: nil, &block)
        add_with_body("POST", target, headers, body, json, &block)
      end

      def put(target, headers: nil, body: nil, json: nil, &block)
        add_with_body("PUT", target, headers, body, json, &block)
      end

      def patch(target, headers: nil, body: nil, json: nil, &block)
        add_with_body("PATCH", target, headers, body, json, &block)
      end

      def size
        @calls.size
      end

      private

      def add_with_body(method, target, headers, body, json, &block)
        if json
          body = JSON.generate(json)
          headers = (headers || {}).merge("Content-Type" => "application/json") do |_k, existing, new_v|
            existing || new_v
          end
        end
        add(method, target, headers: headers, body: body, &block)
      end

      def add(method, target, headers:, body:, &block)
        merged = merge_headers(headers)
        body_bytes = body.to_s.b
        if body_bytes.bytesize > 0 && !merged.any? { |n, _| n.to_s.downcase == "content-length" }
          merged << ["Content-Length", body_bytes.bytesize.to_s]
        end
        call = Call.new(method: method, request_target: target,
          headers: merged, body: body_bytes, callback: block)
        @calls << call
        call
      end

      def merge_headers(headers)
        out = []
        @default_headers.each { |k, v| out << [k.to_s, v.to_s] }
        if headers
          headers.each do |k, v|
            key_down = k.to_s.downcase
            out.reject! { |n, _| n.downcase == key_down }
            out << [k.to_s, v.to_s]
          end
        end
        out
      end
    end
  end
end
