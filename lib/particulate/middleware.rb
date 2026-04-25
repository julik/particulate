# frozen_string_literal: true

module Particulate
  # Rack middleware that intercepts batch POSTs at a configurable
  # path (or prefix) and dispatches each embedded sub-request back
  # through the rest of the middleware chain. Other requests pass
  # through unchanged.
  #
  # Configuration is one line in +config/application.rb+ (or any
  # +config.ru+):
  #
  #   config.middleware.use Particulate::Middleware,
  #     prefix: "/app/batch",
  #     dispatcher: Particulate::FiberDispatcher.new(max_concurrency: 10),
  #     max_calls: 256,
  #     max_part_bytes: 32 * 1024 * 1024,
  #     max_body_bytes: 256 * 1024 * 1024
  #
  # Inner-app semantics: the Server's +inner_app+ is the next link
  # in the middleware chain, so embedded requests flow through
  # everything downstream of this middleware — including
  # ActionDispatch::Executor, session handling, CSRF, and the Rails
  # router. From the controller's perspective there is no
  # difference between a direct hit and a batched hit.
  #
  # Dispatcher lifecycle: the +dispatcher:+ instance is constructed
  # once when the middleware is +use+'d, and held for the lifetime
  # of the process. It is shared across every Puma worker thread
  # that hits this middleware. The two dispatchers behave
  # differently under that sharing:
  #
  # - {ThreadDispatcher} holds a +Concurrent::FixedThreadPool+ that
  #   is shared across all concurrent batches. +max_threads+ is a
  #   process-wide cap.
  # - {FiberDispatcher} holds nothing but a +max_concurrency+
  #   number; the +Async::Reactor+ and +Async::Semaphore+ are
  #   created fresh inside +Sync { ... }+ on every +#dispatch+
  #   call. Two concurrent batches each get their own reactor;
  #   +max_concurrency+ is a per-batch cap.
  #
  # See the dispatcher class docs for the AR-pool-sizing
  # consequences of this distinction.
  #
  # Path matching:
  #
  #   at: "/app/batch"            exact path match
  #   at: %r{\A/app/v\d+/batch\z} regex match
  #   at: ["/a/batch", "/b/batch"] any of these (each item String or Regexp)
  #   prefix: "/app/batch"        path is "/app/batch" or starts with "/app/batch/"
  #
  # Use exactly one of +at:+ or +prefix:+. The prefix variant
  # honors a slash boundary so +/app/batchcake+ does not match
  # +prefix: "/app/batch"+ — only +/app/batch+ itself and
  # +/app/batch/<anything>+.
  class Middleware
    def initialize(app, at: nil, prefix: nil, **server_opts)
      if at.nil? && prefix.nil?
        raise ArgumentError, "Particulate::Middleware needs either at: or prefix:"
      end
      if at && prefix
        raise ArgumentError, "Particulate::Middleware accepts at: or prefix:, not both"
      end

      @app = app
      @path_matcher = build_path_matcher(at: at, prefix: prefix)
      # The Server dispatches each embedded request into +app+ — i.e.
      # the next link in the chain.
      @server = Server.new(app, **server_opts)
    end

    def call(env)
      return @app.call(env) unless intercept?(env)
      @server.call(env)
    end

    private

    def intercept?(env)
      env["REQUEST_METHOD"] == "POST" && @path_matcher.call(env["PATH_INFO"].to_s)
    end

    def build_path_matcher(at:, prefix:)
      if prefix
        bare = prefix.dup.chomp("/").freeze
        with_slash = "#{bare}/".freeze
        ->(path) { path == bare || path.start_with?(with_slash) }
      else
        compile_at(at)
      end
    end

    def compile_at(at)
      case at
      when String
        exact = at.dup.freeze
        ->(path) { path == exact }
      when Regexp
        re = at
        ->(path) { re.match?(path) }
      when Array
        sub_matchers = at.map { |entry| compile_at(entry) }
        ->(path) { sub_matchers.any? { |m| m.call(path) } }
      else
        raise ArgumentError, "Particulate::Middleware at: must be String, Regexp, or Array; got #{at.class}"
      end
    end
  end
end
