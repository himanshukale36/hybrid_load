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

  def test_does_not_fall_back_to_an_unrelated_top_level_constant
    Dir.mktmpdir do |root|
      File.write("#{root}/hybrid_load_admin.rb", "module HybridLoadAdmin; NoSuchConstant; end\n")
      File.write("#{root}/no_such_constant.rb", "class NoSuchConstant; end\n")
      loader = HybridLoad::Loader.new(HybridLoad::Manifest.new(roots: [root]).build)

      loader.setup

      autoload_path = Object.autoload?(:NoSuchConstant)
      Object.send(:remove_const, :NoSuchConstant)
      assert_raises(NameError) { HybridLoadAdmin.send(:const_missing, :NoSuchConstant) }
      refute $LOADED_FEATURES.include?(File.expand_path("#{root}/no_such_constant.rb"))
      Object.autoload(:NoSuchConstant, autoload_path)
    end
  end

  def test_reloading_one_loader_does_not_remove_another_loaders_namespace
    Dir.mktmpdir do |root_a|
      Dir.mktmpdir do |root_b|
        FileUtils.mkdir_p("#{root_a}/hybrid_load_shared")
        FileUtils.mkdir_p("#{root_b}/hybrid_load_shared")
        File.write("#{root_a}/hybrid_load_shared/alpha.rb", "class HybridLoadShared::Alpha; end\n")
        File.write("#{root_b}/hybrid_load_shared/beta.rb", "class HybridLoadShared::Beta; end\n")

        loader_a = HybridLoad::Loader.new(HybridLoad::Manifest.new(roots: [root_a]).build)
        loader_b = HybridLoad::Loader.new(HybridLoad::Manifest.new(roots: [root_b]).build)
        loader_a.enable_reloading.setup
        loader_b.setup

        assert_equal "HybridLoadShared::Alpha", HybridLoadShared::Alpha.name
        assert_equal "HybridLoadShared::Beta", HybridLoadShared::Beta.name

        loader_a.reload

        assert_equal "HybridLoadShared::Beta", HybridLoadShared::Beta.name
        assert_equal "HybridLoadShared::Alpha", HybridLoadShared::Alpha.name
      end
    end
  end

  def test_independent_loaders_keep_their_const_missing_lookup_scoped
    Dir.mktmpdir do |root_a|
      Dir.mktmpdir do |root_b|
        FileUtils.mkdir_p("#{root_a}/hybrid_load_a")
        File.write("#{root_a}/hybrid_load_a.rb", "module HybridLoadA; Thing; end\n")
        File.write("#{root_a}/hybrid_load_a/thing.rb", "class HybridLoadA::Thing; end\n")
        File.write("#{root_b}/hybrid_load_b.rb", "module HybridLoadB; end\n")

        loader_a = HybridLoad::Loader.new(HybridLoad::Manifest.new(roots: [root_a]).build)
        loader_b = HybridLoad::Loader.new(HybridLoad::Manifest.new(roots: [root_b]).build)
        loader_a.setup
        loader_b.setup

        loader_a.eager_load

        assert_equal "HybridLoadA::Thing", HybridLoadA::Thing.name
      end
    end
  end

  def test_installs_implicit_namespaces_lazily_and_resolves_namespace_chains
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p("#{root}/hybrid_load_lazy/child")
      File.write("#{root}/hybrid_load_lazy/child/helper.rb", "class HybridLoadLazy::Child::Helper; end\n")
      File.write("#{root}/hybrid_load_lazy.rb", "module HybridLoadLazy; module Child; Helper; end; end\n")
      loader = HybridLoad::Loader.new(HybridLoad::Manifest.new(roots: [root]).build)

      loader.setup

      assert Object.autoload?(:HybridLoadLazy)
      assert_equal "constant", defined?(HybridLoadLazy::Child::Helper)
      assert_equal "HybridLoadLazy::Child::Helper", HybridLoadLazy::Child::Helper.name
    end
  end

  def test_runs_load_and_unload_callbacks_for_managed_constants
    Dir.mktmpdir do |root|
      path = File.join(root, "hybrid_load_callback.rb")
      File.write(path, "class HybridLoadCallback; VALUE = 1; end\n")
      loaded = []
      unloaded = []
      loader = HybridLoad::Loader.new(HybridLoad::Manifest.new(roots: [root]).build)
      loader.on_load { |cpath, value, source| loaded << [cpath, value, source] }
      loader.on_unload { |cpath, value, source| unloaded << [cpath, value, source] }
      loader.enable_reloading.setup

      assert_equal 1, HybridLoadCallback::VALUE
      assert_equal 1, loaded.count { |event| event.first == "HybridLoadCallback" }
      assert_equal File.expand_path(path), loaded.last.last
      assert_includes loader.diagnostics.map { |event| event.fetch(:event) }, :load

      loader.reload

      assert_equal 1, unloaded.count { |event| event.first == "HybridLoadCallback" }
      assert_equal File.expand_path(path), unloaded.last.last
    end
  end

  def test_preserves_ruby_lexical_inherited_and_private_constant_lookup
    Dir.mktmpdir do |root|
      File.write("#{root}/hybrid_load_parent.rb", <<~RUBY)
        class HybridLoadParent
          SECRET = :ok
          private_constant :SECRET
        end
      RUBY
      File.write("#{root}/hybrid_load_child.rb", <<~RUBY)
        class HybridLoadChild < HybridLoadParent
          VALUE = SECRET
        end
      RUBY
      loader = HybridLoad::Loader.new(HybridLoad::Manifest.new(roots: [root]).build)

      loader.setup
      loader.eager_load

      assert_equal :ok, HybridLoadChild::VALUE
      assert_raises(NameError) { HybridLoadChild.const_get(:SECRET, false) }
    end
  end

  def test_handles_concurrent_first_use_without_duplicate_load_failures
    Dir.mktmpdir do |root|
      File.write("#{root}/hybrid_load_concurrent.rb", "class HybridLoadConcurrent; VALUE = 42; end\n")
      loader = HybridLoad::Loader.new(HybridLoad::Manifest.new(roots: [root]).build)
      loader.setup

      threads = 16.times.map do
        Thread.new { HybridLoadConcurrent::VALUE }
      end

      assert_equal Array.new(16, 42), threads.map(&:value)
    end
  end

  def test_recovers_from_a_failed_require
    Dir.mktmpdir do |root|
      path = File.join(root, "hybrid_load_failed.rb")
      File.write(path, "raise 'temporary failure'\n")
      loader = HybridLoad::Loader.new(HybridLoad::Manifest.new(roots: [root]).build)
      loader.enable_reloading
      loader.setup

      assert_raises(RuntimeError) { HybridLoadFailed }
      File.write(path, "class HybridLoadFailed; end\n")

      loader.reload

      assert_equal "HybridLoadFailed", HybridLoadFailed.name
    end
  end

  def test_handles_circular_constant_references
    Dir.mktmpdir do |root|
      File.write("#{root}/hybrid_load_circular_a.rb", "class HybridLoadCircularA; HybridLoadCircularB; end\n")
      File.write("#{root}/hybrid_load_circular_b.rb", "class HybridLoadCircularB; HybridLoadCircularA; end\n")
      loader = HybridLoad::Loader.new(HybridLoad::Manifest.new(roots: [root]).build)

      loader.setup
      loader.eager_load

      assert_equal "HybridLoadCircularA", HybridLoadCircularA.name
      assert_equal "HybridLoadCircularB", HybridLoadCircularB.name
    end
  end
end
