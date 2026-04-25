# frozen_string_literal: true

# Single-file embedded Rails app used as a test fixture for the
# Particulate dispatchers. The consuming test file is expected to set
# +ActiveSupport::IsolatedExecutionState.isolation_level+ *before*
# requiring this file — the chosen value (+:thread+ or +:fiber+) is
# what the Rails Executor middleware will key per-request state on.
# That setting is process-wide; this file deliberately does not touch
# it.
#
# The shape of the app is intentionally minimal: ActionController plus
# CurrentAttributes, no ActiveRecord, no view templates. We care about
# whether the Rails Executor wraps each batched sub-request cleanly —
# which is observable through Current.* isolation alone. Database
# connection isolation (the other big claim of the supplements) can
# be added later when the value justifies the sqlite3 dep.

require "rails"
require "action_controller/railtie"
require "active_support/current_attributes"
require "logger"

# Per-request scoped state. If the Rails Executor wraps each call
# correctly, every batched sub-request observes Current.user as nil
# at entry and any value it sets is cleared on exit.
class EmbeddedCurrent < ActiveSupport::CurrentAttributes
  attribute :user
end

# Endpoints designed to expose isolation properties:
#
# - +/whoami+ reports the current execution context's keys plus
#   whatever Current.user happens to be at entry. Concurrent calls
#   should see distinct context identifiers and a nil Current.user
#   regardless of what other in-flight calls did.
# - +/set_user+ writes Current.user; the value should not leak past
#   the executor's :complete callbacks.
# - +/echo/:thing+ exercises the routing + params pipeline.
# - +/boom+ raises so we can observe exception → 500 part.
class EmbeddedTestController < ActionController::Base
  def whoami
    render plain: [
      "user=#{EmbeddedCurrent.user.inspect}",
      "thread=#{Thread.current.object_id}",
      "fiber=#{Fiber.current.object_id}"
    ].join(";")
  end

  def set_user
    EmbeddedCurrent.user = params[:user]
    render plain: "set:#{EmbeddedCurrent.user}"
  end

  def echo
    render plain: params[:thing]
  end

  def boom
    raise "kaboom"
  end
end

class EmbeddedTestApp < Rails::Application
  # Quiet the boot. Tests don't need request logs.
  config.logger = Logger.new(IO::NULL)
  config.log_level = :fatal
  config.eager_load = false
  config.consider_all_requests_local = true
  config.secret_key_base = "x" * 64

  # Defaults Rails 8 ships that get in the way of in-process testing:
  # turn off DNS rebinding protection (we hit the app via Rack::MockRequest
  # which uses example.org-ish hosts) and skip CSP / forced-ssl noise.
  config.hosts.clear
  config.host_authorization = {exclude: ->(_req) { true }}

  routes.append do
    get "/whoami", to: "embedded_test#whoami"
    post "/set_user", to: "embedded_test#set_user"
    get "/echo/:thing", to: "embedded_test#echo"
    get "/boom", to: "embedded_test#boom"
  end
end

EmbeddedTestApp.initialize!
