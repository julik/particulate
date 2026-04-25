# frozen_string_literal: true

require "socket"

module ServerSubprocess
  # Boots a child Ruby process that runs Puma serving the embedded
  # Rails app behind a Particulate::Server. Each subprocess owns its
  # own +ActiveSupport::IsolatedExecutionState.isolation_level+, so a
  # +:thread+-mode subprocess and a +:fiber+-mode subprocess can run
  # simultaneously without colliding — which they cannot do inside a
  # single Ruby process.
  class Process
    RUNNER = File.expand_path("server_runner.rb", __dir__).freeze
    READY_TIMEOUT = 30
    SHUTDOWN_TIMEOUT = 10

    attr_reader :url, :mode, :port, :pid

    def initialize(mode:)
      @mode = mode.to_s
      @port = nil
      @pid = nil
      @log_path = nil
      @url = nil
    end

    def start
      @port = pick_free_port
      @log_path = log_path_for(@mode, @port)
      File.write(@log_path, "")

      env = {
        "PARTICULATE_TEST_MODE" => @mode,
        "PARTICULATE_TEST_PORT" => @port.to_s
      }

      @pid = ::Process.spawn(
        env,
        RbConfig.ruby, RUNNER,
        out: @log_path,
        err: [@log_path, "a"]
      )
      @url = "http://127.0.0.1:#{@port}"
      wait_until_listening
      self
    rescue
      stop
      raise
    end

    def stop
      return unless @pid
      ::Process.kill("TERM", @pid)
      wait_with_timeout(SHUTDOWN_TIMEOUT) || force_kill
      @pid = nil
    rescue Errno::ESRCH, Errno::ECHILD
      @pid = nil
    end

    # Read the captured subprocess log — useful for diagnostics on
    # test failure. Returns "" if the log is missing.
    def log
      File.exist?(@log_path) ? File.read(@log_path) : ""
    end

    private

    def pick_free_port
      socket = TCPServer.new("127.0.0.1", 0)
      port = socket.addr[1]
      socket.close
      port
    end

    def wait_until_listening
      deadline = monotonic_now + READY_TIMEOUT
      loop do
        TCPSocket.new("127.0.0.1", @port).close
        return
      rescue Errno::ECONNREFUSED, Errno::EADDRNOTAVAIL, Errno::EAGAIN
        if monotonic_now > deadline
          raise "test server (mode=#{@mode}, port=#{@port}) never came up within #{READY_TIMEOUT}s\n" \
            "subprocess log:\n#{log}"
        end
        # If the subprocess died early, surface that — polling further
        # would wait the full timeout and then complain about a port
        # the dead subprocess never bound.
        if process_exited?
          raise "test server subprocess exited before binding (mode=#{@mode}, port=#{@port})\n" \
            "subprocess log:\n#{log}"
        end
        sleep 0.05
      end
    end

    def process_exited?
      ::Process.waitpid(@pid, ::Process::WNOHANG)
    rescue Errno::ECHILD
      true
    end

    def wait_with_timeout(seconds)
      deadline = monotonic_now + seconds
      loop do
        if ::Process.waitpid(@pid, ::Process::WNOHANG)
          return true
        end
        return false if monotonic_now > deadline
        sleep 0.05
      end
    rescue Errno::ECHILD
      true
    end

    def force_kill
      ::Process.kill("KILL", @pid)
      ::Process.waitpid(@pid)
    rescue Errno::ESRCH, Errno::ECHILD
      # already gone
    end

    def monotonic_now
      ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
    end

    def log_path_for(mode, port)
      dir = File.expand_path("../../tmp", __dir__)
      Dir.mkdir(dir) unless Dir.exist?(dir)
      File.join(dir, "particulate-test-server-#{mode}-#{port}.log")
    end
  end

  # Test-class helper. Lazily boots one subprocess for the given mode
  # on first access, and registers a Minitest.after_run hook to tear
  # it down at the end of the run. Subsequent accesses reuse the
  # same subprocess across all tests in the class.
  module Helper
    def self.included(base)
      base.extend(ClassMethods)
    end

    module ClassMethods
      def use_subprocess(mode:)
        @subprocess_mode = mode
      end

      def subprocess
        @subprocess ||= begin
          process = Process.new(mode: @subprocess_mode).start
          Minitest.after_run { process.stop }
          process
        end
      end
    end

    def subprocess
      self.class.subprocess
    end

    def server_url
      subprocess.url
    end
  end
end
