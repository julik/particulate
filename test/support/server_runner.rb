# frozen_string_literal: true

# Runs inside a test subprocess. Configures the requested dispatcher
# mode, optionally sets the process-wide isolation level (fiber
# mode), boots the embedded Rails app behind a Particulate::Server
# mounted at /batch, and runs Puma on a port handed in via ENV.
#
# The test side talks to this subprocess over real HTTP. It is the
# subprocess that owns the per-mode global state (isolation level,
# dispatcher choice) — the test process itself stays neutral.

mode = ENV.fetch("PARTICULATE_TEST_MODE")
port = Integer(ENV.fetch("PARTICULATE_TEST_PORT"))

# Set isolation level *before* requiring Rails. The supplements call
# this out: switching modes after state has been allocated wipes
# state, and Rails state is allocated at boot.
if mode == "fiber"
  require "active_support/isolated_execution_state"
  ActiveSupport::IsolatedExecutionState.isolation_level = :fiber
end

$LOAD_PATH.unshift File.expand_path("../../lib", __dir__)
require "particulate"
require_relative "embedded_rails_app"

dispatcher = case mode
when "thread"
  Particulate::ThreadDispatcher.new(max_threads: 4)
when "fiber"
  Particulate::FiberDispatcher.new(max_concurrency: 4)
when "sequential"
  Particulate::SequentialDispatcher.new
else
  raise "unknown mode: #{mode}"
end

batch_server = Particulate::Server.new(EmbeddedTestApp, dispatcher: dispatcher)

require "rack/builder"
app = Rack::Builder.new do
  map("/batch") { run batch_server }
  map("/")      { run EmbeddedTestApp }
end.to_app

require "puma"
require "puma/configuration"
require "puma/launcher"
require "puma/log_writer"

config = Puma::Configuration.new do |c|
  c.bind "tcp://127.0.0.1:#{port}"
  c.threads 1, 5
  c.app app
  c.environment "test"
  c.workers 0
end

# Keep Puma quiet — tests capture stdio, but the noise is unhelpful.
log_writer = Puma::LogWriter.new(File.open(File::NULL, "w"), File.open(File::NULL, "w"))
launcher = Puma::Launcher.new(config, log_writer: log_writer)

# Print READY line once the server is bound and accepting. The test
# side polls TCP, but this is a useful belt-and-braces signal in log
# files when something goes wrong.
launcher.events.on_booted { warn "PARTICULATE_TEST_SERVER READY mode=#{mode} port=#{port}" }

trap("TERM") { launcher.stop }
trap("INT")  { launcher.stop }

launcher.run
