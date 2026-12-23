# frozen_string_literal: true

require_relative "test_helper"
require "fileutils"
require "json"
require "open3"
require "tmpdir"

class HybridLoadScenarioMatrixTest < Minitest::Test
  CHILD = <<~'RUBY'
    require "json"
    require "hybrid_load"

    loader = HybridLoad::Loader.load(ENV.fetch("HYBRID_LOAD_SCENARIO_MANIFEST"))
    loader.setup

    expected = JSON.parse(ENV.fetch("HYBRID_LOAD_SCENARIO_EXPECTED"))
    mode = ENV.fetch("HYBRID_LOAD_SCENARIO_MODE")
    if mode == "eager"
      loader.eager_load
    else
      preload = JSON.parse(ENV.fetch("HYBRID_LOAD_SCENARIO_PRELOAD"))
      loader.preload(preload) unless preload.empty?
    end

    expected.each do |cpath|
      value = cpath.split("::").inject(Object) { |parent, name| parent.const_get(name, false) }
      abort "wrong constant: #{cpath}" unless value.is_a?(Module)
    end

    ignored = ENV["HYBRID_LOAD_SCENARIO_IGNORED_CONSTANT"]
    abort "ignored file was loaded" if ignored && Object.const_defined?(ignored.to_sym, false)
    puts "ok"
  RUBY

  SCENARIOS = {
    flat_2000: {
      count: 2000,
      expected: ["HybridLoadScenarioFlatThing0", "HybridLoadScenarioFlatThing1999"]
    },
    nested_1000: {
      count: 1000,
      expected: ["HybridLoadScenarioGenerated::Thing0", "HybridLoadScenarioGenerated::Thing999"]
    },
    explicit_namespace: {
      count: 1,
      expected: ["HybridLoadScenarioExplicit", "HybridLoadScenarioExplicit::Child"]
    },
    ignored_1500: {
      count: 1500,
      expected: ["HybridLoadScenarioKept0", "HybridLoadScenarioKept1499"],
      ignored_constant: "HybridLoadScenarioIgnored0"
    },
    overlapping_roots: {
      count: 1,
      expected: ["HybridLoadScenarioUser", "HybridLoadScenarioUser::Auditable"]
    }
  }.freeze

  SCENARIOS.each_key do |scenario|
    define_method("test_#{scenario}_hybrid_first_use") do
      run_scenario(scenario, mode: "hybrid")
    end

    define_method("test_#{scenario}_full_eager_compatibility") do
      run_scenario(scenario, mode: "eager")
    end
  end

  private
    def run_scenario(name, mode:)
      definition = SCENARIOS.fetch(name)

      Dir.mktmpdir("hybrid-load-#{name}") do |root|
        roots, ignored = build_scenario(name, definition.fetch(:count), root)
        manifest_path = File.join(root, "manifest.json")
        manifest = HybridLoad::Manifest.build(manifest_path, roots: roots, ignore: ignored)

        assert_equal expected_entry_count(name, definition.fetch(:count)), manifest.entries.length

        environment = {
          "HYBRID_LOAD_SCENARIO_MANIFEST" => manifest_path,
          "HYBRID_LOAD_SCENARIO_MODE" => mode,
          "HYBRID_LOAD_SCENARIO_EXPECTED" => JSON.generate(definition.fetch(:expected)),
          "HYBRID_LOAD_SCENARIO_PRELOAD" => JSON.generate([definition.fetch(:expected).first])
        }
        environment["HYBRID_LOAD_SCENARIO_IGNORED_CONSTANT"] = definition[:ignored_constant] if definition[:ignored_constant]

        load_path = File.expand_path("../lib", __dir__)
        stdout, stderr, status = Open3.capture3(environment, RbConfig.ruby, "-I#{load_path}", "-e", CHILD)
        assert status.success?, "#{name} #{mode} failed:\n#{stderr}\n#{stdout}"
        assert_equal "ok", stdout.strip
      end
    end

    def build_scenario(name, count, root)
      case name
      when :flat_2000
        count.times do |index|
          write(root, "hybrid_load_scenario_flat_thing_#{index}.rb", "class HybridLoadScenarioFlatThing#{index}; end\n")
        end
        [[root], []]
      when :nested_1000
        count.times do |index|
          write(root, "hybrid_load_scenario_generated/thing_#{index}.rb", "class HybridLoadScenarioGenerated::Thing#{index}; end\n")
        end
        [[root], []]
      when :explicit_namespace
        write(root, "hybrid_load_scenario_explicit.rb", "module HybridLoadScenarioExplicit; VALUE = HybridLoadScenarioExplicit::Child.value; end\n")
        write(root, "hybrid_load_scenario_explicit/child.rb", "module HybridLoadScenarioExplicit::Child; def self.value = 1; end\n")
        [[root], []]
      when :ignored_1500
        count.times do |index|
          write(root, "hybrid_load_scenario_kept_#{index}.rb", "class HybridLoadScenarioKept#{index}; end\n")
          write(root, "hybrid_load_scenario_ignored/ignored_#{index}.rb", "class HybridLoadScenarioIgnored#{index}; end\n")
        end
        [[root], [File.join(root, "hybrid_load_scenario_ignored")]]
      when :overlapping_roots
        concerns = File.join(root, "concerns")
        write(root, "hybrid_load_scenario_user.rb", "class HybridLoadScenarioUser; include HybridLoadScenarioUser::Auditable; end\n")
        write(concerns, "hybrid_load_scenario_user/auditable.rb", "module HybridLoadScenarioUser::Auditable; end\n")
        [[root, concerns], []]
      end
    end

    def expected_entry_count(name, count)
      case name
      when :flat_2000, :nested_1000 then count
      when :explicit_namespace, :overlapping_roots then 2
      when :ignored_1500 then count
      end
    end

    def write(root, relative_path, body)
      path = File.join(root, relative_path)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, body)
    end
end
