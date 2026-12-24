# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"

begin
  require "rails"
rescue LoadError
  # Rails is an optional runtime dependency. The integration test is skipped
  # in the minimal gem test environment.
end

class HybridLoadRailsAdapterTest < Minitest::Test
  include HybridLoadTestCleanup

  def test_replaces_only_the_main_rails_autoloader
    skip "Rails is not installed" unless defined?(Rails::Application)

    Dir.mktmpdir do |root|
      File.write(File.join(root, "hybrid_load_rails_probe.rb"), "class HybridLoadRailsProbe; end\n")
      manifest_path = File.join(root, "manifest.json")
      HybridLoad::Manifest.build(manifest_path, roots: [root])

      HybridLoad.enable!(manifest: manifest_path)
      autoloaders = Rails::Autoloaders.new

      assert_instance_of HybridLoad::Loader, autoloaders.main
      assert_instance_of Zeitwerk::Loader, autoloaders.once

      autoloaders.main.setup
      assert_equal "HybridLoadRailsProbe", HybridLoadRailsProbe.name
    end
  end
end
