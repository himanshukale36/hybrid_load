# frozen_string_literal: true

require "benchmark"
require "fileutils"
require "json"
require "tmpdir"

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "hybrid_load"

iterations = Integer(ENV.fetch("HYBRID_LOAD_VALIDATION_ITERATIONS", "20"))

Dir.mktmpdir("hybrid-load-validation") do |root|
  app = File.join(root, "app")
  FileUtils.mkdir_p(app)
  1_000.times do |index|
    File.write(File.join(app, "thing_#{index}.rb"), "class Thing#{index}; end\n")
  end

  manifest_path = File.join(root, "manifest.json")
  HybridLoad::Manifest.build(manifest_path, roots: [app])
  raw_payload = File.read(manifest_path)

  validated = Benchmark.realtime do
    iterations.times { HybridLoad::Manifest.load(manifest_path) }
  end
  parsed_only = Benchmark.realtime do
    iterations.times { JSON.parse(raw_payload) }
  end

  puts JSON.generate(
    "iterations" => iterations,
    "entries" => 1_000,
    "manifest_load_seconds" => validated,
    "json_parse_seconds" => parsed_only,
    "validation_overhead_seconds" => validated - parsed_only
  )
end
