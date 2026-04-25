# frozen_string_literal: true

require "net/http"
require "uri"

module Particulate
  class Client
    module Transports
      # Default transport. Posts the multipart body via Net::HTTP
      # and returns a {StreamingResponse} whose +body_chunks+ is
      # an Enumerator that yields chunks as they're read off the
      # wire.
      #
      # Net::HTTP's streaming API only exposes body chunks via a
      # block passed to +read_body+ — push-shaped, not pull-shaped.
      # We bridge it by running the request on a worker thread that
      # pushes each chunk into a Thread::Queue, and exposing a
      # pull-mode Enumerator that drains the queue. Headers are
      # extracted before any body chunks are pushed, so the
      # consumer can inspect the response Content-Type (and pull
      # the boundary out of it) before iterating chunks.
      class NetHttp
        def initialize(open_timeout: nil, read_timeout: nil)
          @open_timeout = open_timeout
          @read_timeout = read_timeout
        end

        def call(url, content_type, body, default_headers)
          uri = URI(url)

          status_box = Queue.new
          headers_box = Queue.new
          chunk_queue = Thread::Queue.new

          worker = Thread.new do
            Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https") do |http|
              http.open_timeout = @open_timeout if @open_timeout
              http.read_timeout = @read_timeout if @read_timeout

              req = Net::HTTP::Post.new(uri.request_uri)
              default_headers.each { |k, v| req[k.to_s] = v.to_s }
              req["Content-Type"] = content_type
              req.body = body

              http.request(req) do |res|
                status_box << Integer(res.code, 10)
                headers_box << response_headers(res)
                res.read_body { |chunk| chunk_queue << chunk }
              end
            end
            chunk_queue << :eof
          rescue => e
            status_box << e unless status_box.closed?
            chunk_queue << e
          end

          # Block until the worker has pushed status + headers (or
          # raised). If the worker raised before sending headers,
          # status_box receives the exception and we surface it.
          first = status_box.pop
          if first.is_a?(Exception)
            worker.join
            raise first
          end
          status = first
          headers = headers_box.pop

          body_chunks = Enumerator.new do |y|
            loop do
              item = chunk_queue.pop
              case item
              when :eof
                break
              when Exception
                raise item
              else
                y << item
              end
            end
            worker.join
          end

          StreamingResponse.new(status: status, headers: headers, body_chunks: body_chunks)
        end

        private

        def response_headers(res)
          headers = HttpMessage::Headers.new
          res.each_capitalized { |name, value| headers.add(name, value) }
          headers
        end
      end
    end
  end
end
