# frozen_string_literal: true

require_relative "lib/particulate/version"

Gem::Specification.new do |spec|
  spec.name          = "particulate"
  spec.version       = Particulate::VERSION
  spec.authors       = ["Julik Tarkhanov"]
  spec.email         = ["me@julik.nl"]

  spec.summary       = "application/http multiplexing for Rack apps"
  spec.description   = "Two-piece library: a client that buffers N HTTP requests into a single multipart/mixed POST, and a Rack server that dispatches each embedded request into a nested Rack app. Speaks the same application/http-in-multipart/mixed protocol as Google's batch endpoints."
  spec.homepage      = "https://github.com/julik/particulate"
  spec.license       = "MIT"
  spec.required_ruby_version = ">= 3.1"

  spec.metadata["homepage_uri"]    = spec.homepage
  spec.metadata["source_code_uri"] = spec.homepage

  spec.files = Dir[
    "lib/**/*.rb",
    "README.md",
    "LICENSE.txt",
    "particulate.gemspec"
  ]
  spec.require_paths = ["lib"]

  spec.add_dependency "rack", ">= 2.2"
  spec.add_dependency "concurrent-ruby", "~> 1.2"
  spec.add_dependency "async", "~> 2.0"

  spec.add_development_dependency "minitest", "~> 5.0"
  spec.add_development_dependency "rake", "~> 13.0"
  spec.add_development_dependency "rails", "~> 8.0"
  spec.add_development_dependency "puma", "~> 6.0"
end
