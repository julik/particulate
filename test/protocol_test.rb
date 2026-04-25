# frozen_string_literal: true

require_relative "test_helper"

class ProtocolTest < Minitest::Test
  P = Particulate::Protocol

  def test_generate_boundary_is_40_hex_chars
    boundary = P.generate_boundary
    assert_match(/\A[0-9a-f]{40}\z/, boundary)
  end

  def test_generate_boundary_is_unique_per_call
    100.times.map { P.generate_boundary }.then { |b| assert_equal 100, b.uniq.size }
  end

  def test_format_request_content_id
    assert_equal "<abc+0>", P.format_request_content_id("abc", 0)
    assert_equal "<abc+42>", P.format_request_content_id("abc", 42)
  end

  def test_format_response_content_id
    assert_equal "<response-abc+0>", P.format_response_content_id("abc", 0)
  end

  def test_parse_content_id_index_request_side
    assert_equal 0, P.parse_content_id_index("<abc+0>")
    assert_equal 42, P.parse_content_id_index("<deadbeef-uuid+42>")
  end

  def test_parse_content_id_index_response_side
    assert_equal 0, P.parse_content_id_index("<response-abc+0>")
    assert_equal 42, P.parse_content_id_index("<response-deadbeef-uuid+42>")
  end

  def test_parse_content_id_index_returns_nil_for_garbage
    assert_nil P.parse_content_id_index(nil)
    assert_nil P.parse_content_id_index("")
    assert_nil P.parse_content_id_index("not-a-content-id")
    assert_nil P.parse_content_id_index("<no-index>")
  end

  def test_parse_content_id_tolerates_missing_brackets
    # Real-world clients sometimes drop the angle brackets.
    assert_equal 7, P.parse_content_id_index("response-abc+7")
  end

  def test_parse_content_type_simple
    media, params = P.parse_content_type("application/http")
    assert_equal "application/http", media
    assert_empty params
  end

  def test_parse_content_type_with_boundary
    media, params = P.parse_content_type("multipart/mixed; boundary=BND")
    assert_equal "multipart/mixed", media
    assert_equal "BND", params["boundary"]
  end

  def test_parse_content_type_with_quoted_boundary
    _, params = P.parse_content_type(%(multipart/mixed; boundary="BND with spaces"))
    assert_equal "BND with spaces", params["boundary"]
  end

  def test_parse_content_type_lowercases_keys
    _, params = P.parse_content_type("text/plain; Charset=UTF-8")
    assert_equal "UTF-8", params["charset"]
  end

  def test_extract_boundary
    assert_equal "BND", P.extract_boundary("multipart/mixed; boundary=BND")
    assert_nil P.extract_boundary("multipart/mixed")
    assert_nil P.extract_boundary(nil)
  end
end
