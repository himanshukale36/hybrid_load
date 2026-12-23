# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"

class HybridLoadLoaderTest < Minitest::Test
  include HybridLoadTestCleanup

  def test_installs_lazy_autoloads_without_a_runtime_directory_scan
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p("#{root}/hybrid_load_billing")
      File.write("#{root}/hybrid_load_billing/invoice.rb", "class HybridLoadBilling::Invoice; end\n")
      manifest = HybridLoad::Manifest.new(roots: [root]).build
      loader = HybridLoad::Loader.new(manifest)

      loader.setup

      assert_equal File.expand_path("#{root}/hybrid_load_billing/invoice.rb"), HybridLoadBilling.autoload?(:Invoice)
      assert_equal "HybridLoadBilling::Invoice", HybridLoadBilling::Invoice.name
    end
  end

  def test_enables_reload_mode
    Dir.mktmpdir do |root|
      manifest = HybridLoad::Manifest.new(roots: [root]).build
      loader = HybridLoad::Loader.new(manifest)
      assert_same loader, loader.enable_reloading
      assert loader.reloading_enabled?
    end
  end

  def test_loads_explicit_namespace_roots_from_the_manifest
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p("#{root}/hybrid_load_billing")
      File.write("#{root}/hybrid_load_billing.rb", "class HybridLoadBilling; X = HybridLoadBilling::Invoice::Error; end\n")
      File.write("#{root}/hybrid_load_billing/invoice.rb", "class HybridLoadBilling::Invoice; class Error < StandardError; end; end\n")
      manifest = HybridLoad::Manifest.new(roots: [root]).build
      loader = HybridLoad::Loader.new(manifest)

      loader.setup
      loader.eager_load

      assert_nil loader.fallback_loader
      assert_equal "HybridLoadBilling::Invoice::Error", HybridLoadBilling::Invoice::Error.name
    end
  end

  def test_preloads_only_requested_constants
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p("#{root}/hybrid_load_billing")
      File.write("#{root}/hybrid_load_user.rb", "class HybridLoadUser; end\n")
      File.write("#{root}/hybrid_load_billing/invoice.rb", "class HybridLoadBilling::Invoice; end\n")
      manifest = HybridLoad::Manifest.new(roots: [root]).build
      loader = HybridLoad::Loader.new(manifest)

      loader.setup
      loader.preload(["HybridLoadBilling::Invoice"])

      assert_equal "HybridLoadBilling::Invoice", HybridLoadBilling::Invoice.name
      assert_equal File.expand_path("#{root}/hybrid_load_user.rb"), Object.autoload?(:HybridLoadUser)
    end
  end

  def test_rebuilds_the_manifest_and_reloads_changed_files_in_development
    Dir.mktmpdir do |root|
      path = File.join(root, "hybrid_load_reloadable.rb")
      File.write(path, "class HybridLoadReloadable; VALUE = 1; end\n")
      manifest = HybridLoad::Manifest.new(roots: [root]).build
      loader = HybridLoad::Loader.new(manifest)

      loader.enable_reloading
      loader.setup
      assert_equal 1, HybridLoadReloadable::VALUE

      File.write(path, "class HybridLoadReloadable; VALUE = 2; end\n")
      loader.reload

      assert_equal 2, HybridLoadReloadable::VALUE
      assert loader.reloading_enabled?
    end
  end
end
