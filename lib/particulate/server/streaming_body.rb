# frozen_string_literal: true

module Particulate
  class Server
    # The Rack 3 streaming shape of {Body}: responds to +call(stream)+ and
    # not to +each+, so the server runs the dispatch in its own request
    # context instead of draining it through an Enumerator.
    #
    # The difference matters under Falcon. Protocol::Rack drains an
    # Enumerable body with +to_enum(:each).next+, which runs +each+ inside
    # an Enumerator fiber. That fiber is not an Async task, so the first
    # scheduler-blocking operation inside {FiberDispatcher}
    # (+Async::Queue#dequeue+) raises "attempt to yield on a not resumed
    # fiber" and the multipart body is cut off mid-stream, with the 200
    # already on the wire. A streaming body is invoked from a real task,
    # where +Sync+ joins the reactor and the fibers interleave as designed.
    #
    # Chunking is unchanged: there is still no Content-Length, and each
    # +stream.write+ is one part on the wire.
    class StreamingBody
      # @param body [Body] the enumerable body to stream
      def initialize(body)
        @body = body
      end

      # @param stream [#write, #close] the Rack 3 stream
      # @return [void]
      def call(stream)
        @body.each { |chunk| stream.write(chunk) }
      ensure
        stream.close
      end

      # Rack lets a server close a body it never ran; idempotent like {Body#close}.
      # @return [void]
      def close
        @body.close
      end
    end
  end
end
