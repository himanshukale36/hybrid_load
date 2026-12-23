# frozen_string_literal: true

require_relative "lib/hybrid_load"

Gem::Specification.new do |spec|
  spec.name = "hybrid_load"
  spec.version = HybridLoad::VERSION
  spec.summary = "Hybrid manifest-backed loading for large Rails applications"
  spec.description = "Maps application constants at build time, preloads selected boot-critical files, and loads the rest on demand."
  spec.authors = ["HybridLoad contributors"]
  spec.email = ["himanshu60.k@gmail.com"]
  spec.homepage = "https://github.com/himanshukale36/hybrid_load"
  spec.license = "MIT"

  spec.required_ruby_version = ">= 3.1"
  spec.files = Dir["lib/**/*", "bin/*", "benchmark/**/*", "README.md", "CHANGELOG.md", "LICENSE"]
  spec.bindir = "bin"
  spec.executables = ["hybrid_load"]
  spec.require_paths = ["lib"]

  spec.add_development_dependency "rake", "~> 13.0"
  spec.add_development_dependency "minitest", "~> 5.0"
  spec.add_development_dependency "zeitwerk", "~> 2.6"
end
