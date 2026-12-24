# frozen_string_literal: true

require_relative "test_helper"
require "open3"
require "tmpdir"

begin
  require "rails"
rescue LoadError
  # Rails is an optional runtime dependency. The integration test is skipped
  # in the minimal gem test environment.
end

class HybridLoadRailsAdapterTest < Minitest::Test
  include HybridLoadTestCleanup

  def test_boots_a_real_rails_application_with_hybrid_load
    skip "Rails is not installed" unless defined?(Rails::Application)

    stdout, stderr, status = boot_fixture(eager_load: false)

    assert status.success?, "Rails fixture failed:\n#{stderr}\n#{stdout}"
    assert_equal "ok", stdout.strip
  end

  def test_preserves_rails_eager_load_configuration
    skip "Rails is not installed" unless defined?(Rails::Application)

    stdout, stderr, status = boot_fixture(eager_load: true)

    assert status.success?, "Rails eager-load fixture failed:\n#{stderr}\n#{stdout}"
    assert_equal "ok", stdout.strip
  end

  private
    def boot_fixture(eager_load:)
      Dir.mktmpdir do |root|
        fixture = File.expand_path("fixtures/rails_app", __dir__)
        models = File.join(fixture, "app", "models")
        manifest_path = File.join(root, "manifest.json")
        HybridLoad::Manifest.build(manifest_path, roots: [models])

        source = <<~RUBY
          require File.expand_path("config/environment", ENV.fetch("HYBRID_LOAD_RAILS_FIXTURE"))
          abort "wrong main loader" unless Rails.autoloaders.main.is_a?(HybridLoad::Loader)
          abort "eager_load changed: \#{Rails.application.config.eager_load.inspect}" unless Rails.application.config.eager_load == (ENV.fetch("HYBRID_LOAD_RAILS_EAGER_LOAD") == "true")
          abort "wrong user" unless User::VALUE == :loaded
          abort "wrong invoice" unless Billing::Invoice::VALUE == :loaded
          puts "ok"
        RUBY
        environment = {
          "HYBRID_LOAD_MANIFEST" => manifest_path,
          "HYBRID_LOAD_RAILS_FIXTURE" => fixture,
          "HYBRID_LOAD_RAILS_EAGER_LOAD" => eager_load.to_s,
          "RAILS_ENV" => "test"
        }
        load_path = File.expand_path("../lib", __dir__)
        Open3.capture3(environment, RbConfig.ruby, "-I#{load_path}", "-e", source)
      end
    end
end
