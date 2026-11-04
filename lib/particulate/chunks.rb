# frozen_string_literal: true

module Particulate
  # The chunks of a Rack body of either shape: an Enumerable body's +each+,
  # or a streaming body's +call(stream)+ with every +stream.write+ handed on.
  # Lazy either way when used as an Enumerator. This is what an in-process
  # consumer (the Rack client transport, the tests) needs; a real server
  # drives the body itself.
  #
  # @example
  #   Particulate.each_chunk(body) { |chunk| socket.write(chunk) }
  #   Particulate.each_chunk(body).to_a.join
  #
  # @param body [#each, #call] a Rack body
  # @yield [String] each chunk as the body produces it
  # @return [Enumerator] when no block is given
  def self.each_chunk(body, &block)
    return enum_for(:each_chunk, body) unless block
    if body.respond_to?(:each)
      body.each(&block)
    else
      body.call(ChunkStream.new(&block))
    end
    nil
  end

  # The stream handed to a streaming body: writes go to the block, the
  # rest of the Rack stream interface is accepted and ignored.
  class ChunkStream
    def initialize(&on_chunk)
      @on_chunk = on_chunk
      @closed = false
    end

    def write(chunk)
      @on_chunk.call(chunk)
      chunk.bytesize
    end

    def <<(chunk)
      write(chunk)
      self
    end

    def flush = nil

    def close = @closed = true

    def closed? = @closed

    def read(*) = nil
  end
end
