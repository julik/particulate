# frozen_string_literal: true

require "rake/testtask"

# Most of the suite — pure Particulate code, no Rails.
Rake::TestTask.new(:test_main) do |t|
  t.libs << "test"
  t.libs << "lib"
  t.test_files = FileList["test/**/*_test.rb"].exclude("test/rails_*_test.rb")
  t.warning = false
end

# Each Rails-integration file mutates a process-wide setting
# (ActiveSupport::IsolatedExecutionState.isolation_level) before
# booting the embedded Rails app. They cannot share a Ruby process
# without one stomping on the other's setup. Each task here runs
# Rake::TestTask, which shells out to a fresh `ruby` invocation, so
# the two Rails suites are naturally isolated.

Rake::TestTask.new(:test_rails_thread) do |t|
  t.libs << "test"
  t.libs << "lib"
  t.test_files = ["test/rails_thread_test.rb"]
  t.warning = false
end

Rake::TestTask.new(:test_rails_fiber) do |t|
  t.libs << "test"
  t.libs << "lib"
  t.test_files = ["test/rails_fiber_test.rb"]
  t.warning = false
end

desc "Run the full test matrix (each Rails suite in its own process)"
task test: %i[test_main test_rails_thread test_rails_fiber]

task default: :test
