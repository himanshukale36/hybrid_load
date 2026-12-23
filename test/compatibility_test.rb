# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "open3"
require "tmpdir"

class HybridLoadCompatibilityTest < Minitest::Test
  EXPECTED_CONSTANTS = [
    "User",
    "Billing::Invoice",
    "HTMLParser",
    "Reports::Report",
    "Generated::Thing0000",
    "Generated::Thing0999",
  ].freeze

  def test_matches_zeitwerk_on_a_large_conventional_tree
    Dir.mktmpdir do |root|
      create_application_tree(root)
      ignored = File.join(root, "ignored")
      manifest_path = File.join(root, "manifest.json")

      inflector = ->(basename, _path) {
        { "html_parser" => "HTMLParser" }.fetch(basename) do
          basename.split("_").map(&:capitalize).join
        end
      }

      HybridLoad::Manifest.build(
        manifest_path,
        roots: [root],
        inflector: inflector,
        ignore: [ignored]
      )

      zeitwerk_output = run_loader("zeitwerk", root, ignored)
      hybrid_load_output = run_loader("hybrid_load", root, ignored, manifest_path)

      assert_equal "ok", zeitwerk_output
      assert_equal "ok", hybrid_load_output
      assert_equal 1004, HybridLoad::Manifest.load(manifest_path).entries.length
    end
  end

  def test_manifest_loader_rejects_a_changed_autoload_root
    Dir.mktmpdir do |root|
      create_application_tree(root)
      manifest = HybridLoad::Manifest.new(roots: [root]).build
      loader = HybridLoad::Loader.new(manifest)
      loader.push_dir(File.join(root, "another_root"))

      error = assert_raises(HybridLoad::Manifest::Error) { loader.setup }
      assert_includes error.message, "missing_from_manifest"
    end
  end

  private
    def create_application_tree(root)
      FileUtils.mkdir_p(File.join(root, "billing"))
      FileUtils.mkdir_p(File.join(root, "reports"))
      FileUtils.mkdir_p(File.join(root, "generated"))
      FileUtils.mkdir_p(File.join(root, "ignored"))

      File.write(File.join(root, "user.rb"), "class User; end\n")
      File.write(File.join(root, "billing", "invoice.rb"), "class Billing::Invoice; end\n")
      File.write(File.join(root, "html_parser.rb"), "class HTMLParser; end\n")
      File.write(File.join(root, "reports", "report.rb"), "class Reports::Report; end\n")
      File.write(File.join(root, "ignored", "ignored_thing.rb"), "class IgnoredThing; end\n")

      1000.times do |index|
        name = format("thing_%04d", index)
        constant = format("Thing%04d", index)
        File.write(File.join(root, "generated", "#{name}.rb"), "class Generated::#{constant}; end\n")
      end
    end

    def run_loader(kind, root, ignored, manifest_path = nil)
      source = if kind == "zeitwerk"
        <<~RUBY
          require "zeitwerk"
          loader = Zeitwerk::Loader.new
          loader.push_dir(ENV.fetch("HYBRID_LOAD_TEST_ROOT"))
          loader.ignore(ENV.fetch("HYBRID_LOAD_TEST_IGNORED"))
          inflector = Zeitwerk::Inflector.new
          inflector.inflect("html_parser" => "HTMLParser")
          loader.inflector = inflector
          loader.setup
          loader.eager_load
        RUBY
      else
        <<~RUBY
          require "hybrid_load"
          loader = HybridLoad::Loader.load(ENV.fetch("HYBRID_LOAD_TEST_MANIFEST"))
          loader.setup
          loader.eager_load
        RUBY
      end

      source += <<~RUBY
        expected = #{EXPECTED_CONSTANTS.inspect}
        expected.each do |cpath|
          value = cpath.split("::").inject(Object) { |parent, name| parent.const_get(name, false) }
          abort "wrong constant: \#{cpath}" unless value.is_a?(Module)
        end
        abort "ignored file was loaded" if Object.const_defined?(:IgnoredThing, false)
        puts "ok"
      RUBY

      environment = {
        "HYBRID_LOAD_TEST_ROOT" => root,
        "HYBRID_LOAD_TEST_IGNORED" => ignored,
      }
      environment["HYBRID_LOAD_TEST_MANIFEST"] = manifest_path if manifest_path
      load_path = File.expand_path("../lib", __dir__)
      command = [RbConfig.ruby, "-I#{load_path}", "-e", source]
      stdout, stderr, status = Open3.capture3(environment, *command)

      assert status.success?, "#{kind} loader failed:\n#{stderr}\n#{stdout}"
      stdout.strip
    end
end
