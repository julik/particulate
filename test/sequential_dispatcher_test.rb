# frozen_string_literal: true

require_relative "test_helper"
require_relative "dispatcher_contract"

class SequentialDispatcherTest < Minitest::Test
  include DispatcherContract

  def dispatcher
    @dispatcher ||= Particulate::SequentialDispatcher.new
  end

  def order
    :submission
  end

  def test_runs_on_calling_thread
    seen_thread = nil
    dispatcher.dispatch([-> { seen_thread = Thread.current }]) { |_| }
    assert_equal Thread.current, seen_thread
  end
end
