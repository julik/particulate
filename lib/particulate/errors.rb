# frozen_string_literal: true

module Particulate
  class Error < StandardError; end
  class ProtocolError < Error; end
  class ParseError < ProtocolError; end

  # The outer request body exceeds the configured byte cap. Caught by
  # Server#call, which converts this into a 413 Payload Too Large
  # outer response.
  class BodyTooLargeError < ProtocolError; end
end
