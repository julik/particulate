# frozen_string_literal: true

module Particulate
  class Error < StandardError; end
  class ProtocolError < Error; end
  class ParseError < ProtocolError; end
end
