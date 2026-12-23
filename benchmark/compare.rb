# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "tmpdir"
require_relative "../lib/hybrid_load"

SCENARIOS = [
  ["flat_2000", 2000],
  ["nested_1000", 1000],
  ["explicit_namespace", 1],
  ["ignored_1500", 1500],
  ["overlapping_roots", 1]
].freeze

CHILD = <<~'RUBY'
  require "json"
  require "benchmark"

  roots = ENV.fetch("HYBRID_LOAD_BENCH_ROOTS").split(File::PATH_SEPARATOR)
  expected = JSON.parse(ENV.fetch("HYBRID_LOAD_BENCH_EXPECTED"))
  eager = ENV.fetch("HYBRID_LOAD_BENCH_EAGER") == "1"
  kind = ENV.fetch("HYBRID_LOAD_BENCH_KIND")

  started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  loader = if kind == "zeitwerk"
    require "zeitwerk"
    instance = Zeitwerk::Loader.new
    roots.each { |root| instance.push_dir(root) }
    ignored = ENV["HYBRID_LOAD_BENCH_IGNORE"]
    instance.ignore(ignored) if ignored
    instance
  else
    require "hybrid_load"
    HybridLoad::Loader.load(ENV.fetch("HYBRID_LOAD_BENCH_MANIFEST"))
  end

  setup_started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  loader.setup
  setup_seconds = Process.clock_gettime(Process::CLOCK_MONOTONIC) - setup_started

  load_started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  if eager
    loader.eager_load
  else
    expected.each do |cpath|
      cpath.split("::").inject(Object) { |parent, name| parent.const_get(name, false) }
    end
  end
  load_seconds = Process.clock_gettime(Process::CLOCK_MONOTONIC) - load_started

  puts JSON.generate(
    "total" => Process.clock_gettime(Process::CLOCK_MONOTONIC) - started,
    "setup" => setup_seconds,
    "load" => load_seconds
  )
RUBY

def write(path, body)
  FileUtils.mkdir_p(File.dirname(path))
  File.write(path, body)
end

def build_scenario(name, count, root)
  case name
  when "flat_2000"
    count.times do |index|
      write(File.join(root, "flat_thing_#{index}.rb"), "class FlatThing#{index}; end\n")
    end
    [[root], [], ["FlatThing0", "FlatThing#{count - 1}"]]
  when "nested_1000"
    count.times do |index|
      write(File.join(root, "generated", "thing_#{index}.rb"), "class Generated::Thing#{index}; end\n")
    end
    [[root], [], ["Generated::Thing0", "Generated::Thing#{count - 1}"]]
  when "explicit_namespace"
    write(File.join(root, "explicit.rb"), "module Explicit; VALUE = Explicit::Child.value; end\n")
    write(File.join(root, "explicit", "child.rb"), "module Explicit::Child; def self.value = 1; end\n")
    [[root], [], ["Explicit", "Explicit::Child"]]
  when "ignored_1500"
    count.times do |index|
      write(File.join(root, "kept_#{index}.rb"), "class Kept#{index}; end\n")
      write(File.join(root, "ignored", "ignored_#{index}.rb"), "class Ignored#{index}; end\n")
    end
    [[root], [File.join(root, "ignored")], ["Kept0", "Kept#{count - 1}"]]
  when "overlapping_roots"
    concerns = File.join(root, "concerns")
    write(File.join(root, "user.rb"), "class User; include User::Auditable; end\n")
    write(File.join(concerns, "user", "auditable.rb"), "module User::Auditable; end\n")
    [[root, concerns], [], ["User", "User::Auditable"]]
  else
    raise "unknown scenario: #{name}"
  end
end

def run_case(kind, eager, roots, ignored, manifest, expected)
  environment = {
    "HYBRID_LOAD_BENCH_KIND" => kind,
    "HYBRID_LOAD_BENCH_EAGER" => eager ? "1" : "0",
    "HYBRID_LOAD_BENCH_ROOTS" => roots.join(File::PATH_SEPARATOR),
    "HYBRID_LOAD_BENCH_EXPECTED" => JSON.generate(expected),
    "HYBRID_LOAD_BENCH_MANIFEST" => manifest
  }
  environment["HYBRID_LOAD_BENCH_IGNORE"] = ignored.first if ignored.any?
  load_path = File.expand_path("../lib", __dir__)
  stdout, stderr, status = Open3.capture3(environment, RbConfig.ruby, "-I#{load_path}", "-e", CHILD)
  raise "#{kind} failed: #{stderr}\n#{stdout}" unless status.success?

  JSON.parse(stdout)
end

Dir.mktmpdir("hybrid-load-benchmark") do |directory|
  SCENARIOS.each do |name, count|
    root = File.join(directory, name)
    roots, ignored, expected = build_scenario(name, count, root)
    manifest_path = File.join(root, "manifest.json")
    HybridLoad::Manifest.build(manifest_path, roots: roots, ignore: ignored)

    [true, false].each do |eager|
      ["zeitwerk", "hybrid_load"].each do |kind|
        result = run_case(kind, eager, roots, ignored, manifest_path, expected)
        mode = eager ? "eager" : "lazy-first-use"
        puts [name, mode, kind, JSON.generate(result)].join("\t")
      end
    end
  end
end
