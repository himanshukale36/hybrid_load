# frozen_string_literal: true

task :test do
  Dir["test/**/*_test.rb"].sort.each do |file|
    ruby "-Ilib:test", file
  end
end

task :benchmark do
  ruby "benchmark/compare.rb"
end

namespace :hybrid_load do
  desc "Build a manifest from the booted Rails autoloader"
  task :build do
    require File.expand_path("config/environment", Dir.pwd)
    require "hybrid_load"

    loader = Rails.autoloaders.main
    roots = loader.dirs(ignored: true)
    ignored = loader.instance_variable_get(:@ignored_paths).to_a
    output = ENV.fetch("HYBRID_LOAD_MANIFEST", "tmp/cache/rails/autoload_manifest.json")

    HybridLoad::Manifest.build(
      output,
      roots: roots,
      inflector: loader.inflector,
      ignore: ignored
    )
    puts "Built #{HybridLoad::Manifest.load(output).entries.length} entries at #{output}"
  end
end

task default: :test
