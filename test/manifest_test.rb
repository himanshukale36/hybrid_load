# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"

class HybridLoadManifestTest < Minitest::Test
  include HybridLoadTestCleanup

  def test_builds_and_round_trips_a_manifest
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p("#{root}/billing")
      File.write("#{root}/user.rb", "class HybridLoadUser; end\n")
      File.write("#{root}/billing/invoice.rb", "class HybridLoadBilling::Invoice; end\n")
      path = "#{root}/manifest.json"

      HybridLoad::Manifest.build(path, roots: [root])
      manifest = HybridLoad::Manifest.load(path)

      assert_equal ["Billing::Invoice", "User"], manifest.entries.map { |entry| entry.fetch("constant") }
      assert_equal 64, manifest.digest.length
    end
  end

  def test_supports_explicit_namespace_layouts
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p("#{root}/hybrid_load_billing")
      File.write("#{root}/hybrid_load_billing.rb", "module HybridLoadBilling; end\n")
      File.write("#{root}/hybrid_load_billing/invoice.rb", "class HybridLoadBilling::Invoice; end\n")

      manifest = HybridLoad::Manifest.new(roots: [root]).build
      manifest.install

      assert_equal true, manifest.entries.find { |entry| entry.fetch("constant") == "HybridLoadBilling" }.fetch("explicit_namespace")
      assert_equal "HybridLoadBilling::Invoice", HybridLoadBilling::Invoice.name
    end
  end

  def test_keeps_the_first_root_and_records_shadowed_files
    Dir.mktmpdir do |first_root|
      Dir.mktmpdir do |second_root|
        File.write("#{first_root}/hybrid_load_user.rb", "class HybridLoadUser; VALUE = :first; end\n")
        shadowed_path = "#{second_root}/hybrid_load_user.rb"
        File.write(shadowed_path, "class HybridLoadUser; VALUE = :second; end\n")

        manifest = HybridLoad::Manifest.new(roots: [first_root, second_root]).build

        assert_equal [File.expand_path(shadowed_path)], manifest.shadowed
        assert_equal File.expand_path("#{first_root}/hybrid_load_user.rb"), manifest.path_for("HybridLoadUser")
      end
    end
  end

  def test_exposes_expected_constant_paths
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p("#{root}/hybrid_load_billing")
      file = "#{root}/hybrid_load_billing/invoice.rb"
      File.write(file, "class HybridLoadBilling::Invoice; end\n")

      manifest = HybridLoad::Manifest.new(roots: [root]).build

      assert_equal "Object", manifest.cpath_expected_at(root)
      assert_equal "HybridLoadBilling", manifest.cpath_expected_at("#{root}/hybrid_load_billing")
      assert_equal "HybridLoadBilling::Invoice", manifest.cpath_expected_at(file)
    end
  end

  def test_rejects_a_tampered_manifest_digest
    Dir.mktmpdir do |root|
      source = File.join(root, "user.rb")
      manifest_path = File.join(root, "manifest.json")
      File.write(source, "class HybridLoadUser; end\n")
      HybridLoad::Manifest.build(manifest_path, roots: [root])
      payload = JSON.parse(File.read(manifest_path))
      payload["digest"] = "0" * 64
      File.write(manifest_path, JSON.generate(payload))

      assert_raises(HybridLoad::Manifest::Error) { HybridLoad::Manifest.load(manifest_path) }
    end
  end

  def test_resolves_relative_manifest_paths_from_the_manifest_directory
    Dir.mktmpdir do |parent|
      root = File.join(parent, "app")
      manifest_path = File.join(parent, "manifest.json")
      FileUtils.mkdir_p(root)
      File.write(File.join(root, "user.rb"), "class HybridLoadUser; end\n")
      manifest = HybridLoad::Manifest.build(manifest_path, roots: [root])
      payload = JSON.parse(File.read(manifest_path))
      payload["roots"] = ["app"]
      payload["entries"].each do |entry|
        entry["path"] = entry.fetch("path").delete_prefix("#{parent}/")
        entry["root"] = "app"
      end
      File.write(manifest_path, JSON.generate(payload))

      loaded = HybridLoad::Manifest.load(manifest_path)

      assert_equal manifest.roots, loaded.roots
      assert_equal manifest.entries, loaded.entries
    end
  end

  def test_writes_portable_relative_paths
    Dir.mktmpdir do |parent|
      source = File.join(parent, "source")
      destination = File.join(parent, "destination")
      FileUtils.mkdir_p(File.join(source, "app"))
      File.write(File.join(source, "app", "user.rb"), "class HybridLoadPortableUser; end\n")
      manifest_path = File.join(source, "manifest.json")

      manifest = HybridLoad::Manifest.build(manifest_path, roots: [File.join(source, "app")])
      payload = JSON.parse(File.read(manifest_path))

      refute payload.fetch("roots").any? { |path| path.start_with?(File::SEPARATOR) }
      refute payload.fetch("entries").any? { |entry| entry.fetch("path").start_with?(File::SEPARATOR) }

      FileUtils.mkdir_p(destination)
      FileUtils.cp_r(File.join(source, "app"), destination)
      FileUtils.cp(manifest_path, destination)
      loaded = HybridLoad::Manifest.load(File.join(destination, "manifest.json"))

      assert_equal File.join(destination, "app"), loaded.roots.first
      assert loaded.managed_path?(File.join(destination, "app", "user.rb"))
      assert_equal manifest.entries.map { |entry| entry.fetch("constant") }, loaded.entries.map { |entry| entry.fetch("constant") }
    end
  end

  def test_resolves_build_roots_from_the_working_directory
    Dir.mktmpdir do |root|
      Dir.chdir(root) do
        FileUtils.mkdir_p("app/models")
        File.write("app/models/user.rb", "class HybridLoadWorkingDirectoryUser; end\n")

        manifest = HybridLoad::Manifest.build("tmp/cache/manifest.json", roots: ["app/models"])

        assert_equal File.expand_path("app/models"), manifest.roots.first
        assert File.exist?("tmp/cache/manifest.json")
      end
    end
  end

  def test_reads_legacy_absolute_path_manifests
    Dir.mktmpdir do |root|
      source = File.join(root, "user.rb")
      manifest_path = File.join(root, "manifest.json")
      File.write(source, "class HybridLoadLegacyManifestUser; end\n")
      manifest = HybridLoad::Manifest.build(manifest_path, roots: [root])
      payload = JSON.parse(File.read(manifest_path))
      entries = manifest.entries
      roots = manifest.roots
      ignore = manifest.ignored_paths
      shadowed = manifest.shadowed
      payload["version"] = 1
      payload["roots"] = roots
      payload["ignore"] = ignore
      payload["shadowed"] = shadowed
      payload["entries"] = entries
      payload["digest"] = Digest::SHA256.hexdigest(JSON.generate(entries))
      payload["fingerprint"] = Digest::SHA256.hexdigest(JSON.generate(
        "version" => 1,
        "roots" => roots,
        "ignore" => ignore,
        "shadowed" => shadowed,
        "entries" => entries
      ))
      File.write(manifest_path, JSON.generate(payload))

      loaded = HybridLoad::Manifest.load(manifest_path)

      assert_equal manifest.entries, loaded.entries
    end
  end

  def test_rejects_a_manifest_without_a_digest
    Dir.mktmpdir do |root|
      source = File.join(root, "user.rb")
      manifest_path = File.join(root, "manifest.json")
      File.write(source, "class HybridLoadMissingDigest; end\n")
      HybridLoad::Manifest.build(manifest_path, roots: [root])
      payload = JSON.parse(File.read(manifest_path))
      payload["digest"] = nil
      File.write(manifest_path, JSON.generate(payload))

      assert_raises(HybridLoad::Manifest::Error) { HybridLoad::Manifest.load(manifest_path) }
    end
  end

  def test_rechecks_filesystem_paths_after_a_successful_validation
    Dir.mktmpdir do |root|
      source = File.join(root, "user.rb")
      File.write(source, "class HybridLoadRevalidated; end\n")
      manifest = HybridLoad::Manifest.new(roots: [root]).build

      FileUtils.rm(source)

      assert_raises(HybridLoad::Manifest::Error) { manifest.validate! }
    end
  end

  def test_rejects_symlink_directory_cycles
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p(File.join(root, "nested"))
      File.symlink(root, File.join(root, "nested", "back_to_root"))

      assert_raises(HybridLoad::Manifest::UnsupportedLayout) do
        HybridLoad::Manifest.new(roots: [root]).build
      end
    end
  end

  def test_accepts_unicode_constant_names
    Dir.mktmpdir do |root|
      path = File.join(root, "étage.rb")
      File.write(path, "class Étage; end\n")
      manifest = HybridLoad::Manifest.new(roots: [root]).build

      assert_equal "Étage", manifest.entries.fetch(0).fetch("constant")
      manifest.install
      assert_equal "Étage", Étage.name
    end
  end

  def test_preserves_existing_manifest_permissions_when_publishing
    Dir.mktmpdir do |root|
      source = File.join(root, "user.rb")
      manifest_path = File.join(root, "manifest.json")
      File.write(source, "class HybridLoadPermissionUser; end\n")
      File.write(manifest_path, "old")
      File.chmod(0o640, manifest_path)
      manifest = HybridLoad::Manifest.new(roots: [root]).build

      manifest.write(manifest_path)

      assert_equal 0o640, File.stat(manifest_path).mode & 0o777
    end
  end

  def test_rejects_empty_and_trailing_constant_paths
    Dir.mktmpdir do |root|
      File.write(File.join(root, "user.rb"), "class HybridLoadUser; end\n")

      assert_raises(HybridLoad::Manifest::Error) do
        HybridLoad::Manifest.new(roots: [root], inflector: ->(_basename, _path) { "" }).build
      end
      assert_raises(HybridLoad::Manifest::Error) do
        HybridLoad::Manifest.new(roots: [root], inflector: ->(_basename, _path) { "User::" }).build
      end
    end
  end
end
