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

  def test_supports_custom_root_namespaces
    Dir.mktmpdir do |root|
      File.write(File.join(root, "widget.rb"), "class HybridLoadCustomRoot::Widget; end\n")
      FileUtils.mkdir_p(File.join(root, "reports"))
      File.write(File.join(root, "reports", "report.rb"), "class HybridLoadCustomRoot::Reports::Report; end\n")
      Object.const_set(:HybridLoadCustomRoot, Module.new) unless Object.const_defined?(:HybridLoadCustomRoot, false)
      loader = HybridLoad::Loader.new(HybridLoad::Manifest.new(roots: [root]).build)
      loader.enable_reloading.push_dir(root, namespace: HybridLoadCustomRoot).setup

      assert_equal File.expand_path(File.join(root, "widget.rb")), HybridLoadCustomRoot.autoload?(:Widget)
      assert_equal "HybridLoadCustomRoot::Widget", HybridLoadCustomRoot::Widget.name
      assert_equal "HybridLoadCustomRoot", loader.cpath_expected_at(root)
      assert_equal "HybridLoadCustomRoot::Reports", loader.cpath_expected_at(File.join(root, "reports"))

      loader.reload

      assert_equal "HybridLoadCustomRoot::Widget", HybridLoadCustomRoot::Widget.name
    end
  end

  def test_supports_collapsed_directories
    Dir.mktmpdir do |root|
      collapsed = File.join(root, "concerns")
      nested = File.join(collapsed, "hybrid_load_collapsed_reports")
      FileUtils.mkdir_p(nested)
      File.write(File.join(collapsed, "hybrid_load_collapsed_user.rb"), "class HybridLoadCollapsedUser; end\n")
      File.write(File.join(nested, "user.rb"), "class HybridLoadCollapsedReports::User; end\n")
      loader = HybridLoad::Loader.new(HybridLoad::Manifest.new(roots: [root]).build)
      loader.enable_reloading.collapse(collapsed).setup

      assert_equal File.expand_path(File.join(collapsed, "hybrid_load_collapsed_user.rb")), Object.autoload?(:HybridLoadCollapsedUser)
      assert_equal "HybridLoadCollapsedUser", HybridLoadCollapsedUser.name
      assert_equal "Object", loader.cpath_expected_at(collapsed)
      assert_equal "HybridLoadCollapsedReports", loader.cpath_expected_at(nested)

      loader.reload

      assert_equal "HybridLoadCollapsedUser", HybridLoadCollapsedUser.name
      assert_equal "HybridLoadCollapsedReports::User", HybridLoadCollapsedReports::User.name
    end
  end

  def test_applies_multiple_collapsed_ancestors
    Dir.mktmpdir do |root|
      nested = File.join(root, "one", "two")
      FileUtils.mkdir_p(nested)
      path = File.join(nested, "hybrid_load_multiple_collapse.rb")
      File.write(path, "class HybridLoadMultipleCollapse; end\n")
      loader = HybridLoad::Loader.new(HybridLoad::Manifest.new(roots: [root]).build)
      loader.collapse(File.join(root, "one"), nested).setup

      assert_equal path, Object.autoload?(:HybridLoadMultipleCollapse)
      assert_equal "HybridLoadMultipleCollapse", HybridLoadMultipleCollapse.name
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

  def test_repeated_setup_is_idempotent_and_preserves_reload_ownership
    Dir.mktmpdir do |root|
      path = File.join(root, "hybrid_load_setup_again.rb")
      File.write(path, "class HybridLoadSetupAgain; end\n")
      loader = HybridLoad::Loader.new(HybridLoad::Manifest.new(roots: [root]).build)

      loader.enable_reloading.setup
      loader.setup

      assert_equal File.expand_path(path), Object.autoload?(:HybridLoadSetupAgain)
      loader.reload
      assert_equal File.expand_path(path), Object.autoload?(:HybridLoadSetupAgain)
    end
  end

  def test_does_not_fall_back_to_a_top_level_constant_for_scoped_lookup
    Dir.mktmpdir do |root|
      File.write("#{root}/hybrid_load_admin.rb", "module HybridLoadAdmin; end\n")
      File.write("#{root}/hybrid_load_top_level_user.rb", "class HybridLoadTopLevelUser; end\n")
      loader = HybridLoad::Loader.new(HybridLoad::Manifest.new(roots: [root]).build)

      loader.setup

      assert_raises(NameError) do
        HybridLoadAdmin.const_get(:HybridLoadTopLevelUser, false)
      end
      assert_equal File.expand_path("#{root}/hybrid_load_top_level_user.rb"), Object.autoload?(:HybridLoadTopLevelUser)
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

  def test_targeted_callbacks_receive_value_and_path
    Dir.mktmpdir do |root|
      path = File.join(root, "hybrid_load_callback_targeted.rb")
      File.write(path, "class HybridLoadCallbackTargeted; end\n")
      loaded = []
      unloaded = []
      loader = HybridLoad::Loader.new(HybridLoad::Manifest.new(roots: [root]).build)
      loader.on_load("HybridLoadCallbackTargeted") { |value, source| loaded << [value, source] }
      loader.on_unload("HybridLoadCallbackTargeted") { |value, source| unloaded << [value, source] }
      loader.enable_reloading.setup

      assert_equal "HybridLoadCallbackTargeted", HybridLoadCallbackTargeted.name
      assert_equal [[HybridLoadCallbackTargeted, File.expand_path(path)]], loaded

      loader.reload

      assert_equal "HybridLoadCallbackTargeted", unloaded.first.first.name
      assert_equal File.expand_path(path), unloaded.first.last
    end
  end

  def test_eager_load_dir_validates_managed_directories_and_exclusions
    Dir.mktmpdir do |root|
      empty_root = File.join(root, "empty")
      FileUtils.mkdir_p(empty_root)
      File.write(File.join(root, "hybrid_load_eager_dir.rb"), "class HybridLoadEagerDir; end\n")
      outside = Dir.mktmpdir
      loader = HybridLoad::Loader.new(HybridLoad::Manifest.new(roots: [root]).build)
      loader.do_not_eager_load(root).setup

      assert_same loader, loader.eager_load_dir(empty_root)
      assert_same loader, loader.eager_load_dir(root)
      assert_raises(HybridLoad::Manifest::Error) { loader.eager_load_dir(outside) }
      assert Object.autoload?(:HybridLoadEagerDir)
    ensure
      FileUtils.remove_entry(outside) if outside && File.exist?(outside)
    end
  end

  def test_full_eager_load_honors_directory_exclusions
    Dir.mktmpdir do |root|
      excluded = File.join(root, "excluded")
      FileUtils.mkdir_p(excluded)
      File.write(File.join(root, "hybrid_load_eager_kept.rb"), "class HybridLoadEagerKept; end\n")
      File.write(File.join(excluded, "hybrid_load_eager_excluded.rb"), "class HybridLoadEagerExcluded; end\n")
      loader = HybridLoad::Loader.new(HybridLoad::Manifest.new(roots: [root]).build)
      loader.do_not_eager_load(excluded).setup

      loader.eager_load

      assert_nil Object.autoload?(:HybridLoadEagerKept)
      assert Object.const_defined?(:Excluded, false)
      assert Object.const_get(:Excluded, false).autoload?(:HybridLoadEagerExcluded)
    end
  end

  def test_unload_removes_owned_synthetic_namespaces
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p("#{root}/hybrid_load_unload_namespace/child")
      File.write("#{root}/hybrid_load_unload_namespace/child/helper.rb", "class HybridLoadUnloadNamespace::Child::Helper; end\n")
      loader = HybridLoad::Loader.new(HybridLoad::Manifest.new(roots: [root]).build)

      loader.setup
      assert_equal "HybridLoadUnloadNamespace::Child::Helper", HybridLoadUnloadNamespace::Child::Helper.name
      loader.unload

      refute Object.const_defined?(:HybridLoadUnloadNamespace, false)
    end
  end

  def test_overlapping_manifest_does_not_claim_another_loaders_constant
    Dir.mktmpdir do |root_a|
      Dir.mktmpdir do |root_b|
        path_a = File.join(root_a, "hybrid_load_overlap.rb")
        path_b = File.join(root_b, "hybrid_load_overlap.rb")
        File.write(path_a, "class HybridLoadOverlap; end\n")
        File.write(path_b, "class HybridLoadOverlap; end\n")
        loaded_a = []
        loaded_b = []
        loader_a = HybridLoad::Loader.new(HybridLoad::Manifest.new(roots: [root_a]).build)
        loader_b = HybridLoad::Loader.new(HybridLoad::Manifest.new(roots: [root_b]).build)
        loader_a.on_load { |cpath, value, source| loaded_a << [cpath, value, source] }
        loader_b.on_load { |cpath, value, source| loaded_b << [cpath, value, source] }

        loader_a.setup
        loader_b.setup
        HybridLoadOverlap
        loader_b.unload

        assert_equal "HybridLoadOverlap", HybridLoadOverlap.name
        assert_equal File.expand_path(path_a), $LOADED_FEATURES.find { |feature| feature == File.expand_path(path_a) }
        assert_equal 1, loaded_a.length
        assert_empty loaded_b
      end
    end
  end

  def test_loads_and_unloads_deferred_children_under_a_preexisting_namespace
    Dir.mktmpdir do |root|
      File.write(File.join(root, "hybrid_load_preexisting.rb"), "module HybridLoadPreexisting; end\n")
      FileUtils.mkdir_p(File.join(root, "hybrid_load_preexisting"))
      File.write(File.join(root, "hybrid_load_preexisting", "child.rb"), "class HybridLoadPreexisting::Child; end\n")
      require File.join(root, "hybrid_load_preexisting.rb")
      loader = HybridLoad::Loader.new(HybridLoad::Manifest.new(roots: [root]).build)

      loader.enable_reloading.setup
      old_child = HybridLoadPreexisting::Child
      loader.reload

      refute_same old_child, HybridLoadPreexisting::Child
    ensure
      Object.send(:remove_const, :HybridLoadPreexisting) if Object.const_defined?(:HybridLoadPreexisting, false)
    end
  end

  def test_notifies_managed_require_relative_dependencies_after_loading
    Dir.mktmpdir do |root|
      File.write(File.join(root, "hybrid_load_relative_a.rb"), "require_relative 'hybrid_load_relative_b'\nclass HybridLoadRelativeA; end\n")
      File.write(File.join(root, "hybrid_load_relative_b.rb"), "class HybridLoadRelativeB; end\n")
      loaded = []
      loader = HybridLoad::Loader.new(HybridLoad::Manifest.new(roots: [root]).build)
      loader.on_load { |cpath, _value, _source| loaded << cpath }

      loader.setup
      HybridLoadRelativeA

      assert_equal ["HybridLoadRelativeB", "HybridLoadRelativeA"].sort, loaded.sort
      assert_equal 1, loaded.count { |cpath| cpath == "HybridLoadRelativeB" }
    end
  end

  def test_preserves_standard_library_native_extension_and_require_hook_loading
    require "rubygems"
    require "rake"
    require "set"
    require "digest/sha2"
    assert_equal Gem::Specification.find_by_name("rake").version.to_s, Rake::VERSION
    assert_operator Digest::SHA256.digest("hybrid").bytesize, :>, 0

    events = []
    wrapper = Module.new do
      define_method(:require) do |path|
        events << path
        super(path)
      end
    end
    Kernel.prepend(wrapper)

    Dir.mktmpdir do |root|
      path = File.join(root, "hybrid_load_require_hook.rb")
      File.write(path, "class HybridLoadRequireHook; end\n")
      loader = HybridLoad::Loader.new(HybridLoad::Manifest.new(roots: [root]).build)
      loader.setup

      require path

      assert_includes events, path
      assert_equal "HybridLoadRequireHook", HybridLoadRequireHook.name
    end
  end

  def test_missing_constant_definition_raises_name_error_without_recursing
    Dir.mktmpdir do |root|
      File.write(File.join(root, "hybrid_load_missing_definition.rb"), "class HybridLoadOther; end\n")
      loader = HybridLoad::Loader.new(HybridLoad::Manifest.new(roots: [root]).build)

      loader.setup

      assert_raises(NameError) { HybridLoadMissingDefinition }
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
      loaded = []
      loader = HybridLoad::Loader.new(HybridLoad::Manifest.new(roots: [root]).build)
      loader.on_load { |cpath, _value, _path| loaded << cpath }
      loader.setup

      threads = 16.times.map do
        Thread.new { HybridLoadConcurrent::VALUE }
      end

      assert_equal Array.new(16, 42), threads.map(&:value)
      assert_equal ["HybridLoadConcurrent"], loaded
    end
  end

  def test_stress_tests_concurrent_manifest_access_and_callbacks
    Dir.mktmpdir do |root|
      path = File.join(root, "hybrid_load_concurrent_access.rb")
      File.write(path, "class HybridLoadConcurrentAccess; VALUE = 42; end\n")
      loaded = Queue.new
      unloaded = Queue.new
      errors = Queue.new
      loader = HybridLoad::Loader.new(HybridLoad::Manifest.new(roots: [root]).build)
      loader.on_load { |cpath, _value, _source| loaded << cpath }
      loader.on_unload { |cpath, _value, _source| unloaded << cpath }
      loader.enable_reloading.setup

      threads = 16.times.map do
        Thread.new do
          25.times do
            HybridLoadConcurrentAccess::VALUE
            manifest = loader.manifest
            raise "missing path index" unless manifest.managed_path?(path)
            raise "missing constant index" unless manifest.path_for("HybridLoadConcurrentAccess") == path
            manifest.notify_loaded_path(path)
          rescue StandardError => error
            errors << error
          end
        end
      end
      threads.each(&:join)

      assert errors.empty?, errors.size.times.map { errors.pop.message }.join("\n")
      assert_equal ["HybridLoadConcurrentAccess"], loaded.size.times.map { loaded.pop }

      loader.unload

      assert_equal ["HybridLoadConcurrentAccess"], unloaded.size.times.map { unloaded.pop }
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
