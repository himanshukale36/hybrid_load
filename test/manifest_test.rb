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
end
