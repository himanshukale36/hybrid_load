# frozen_string_literal: true

require_relative "boot"
require "rails/application"
require "action_controller/railtie"
require "pathname"

module HybridLoadRailsFixture
  class Application < Rails::Application
    config.root = Pathname.new(File.expand_path("..", __dir__))
    config.load_defaults 7.1
    config.eager_load = ENV.fetch("HYBRID_LOAD_RAILS_EAGER_LOAD", "false") == "true"
    config.secret_key_base = "hybrid-load-fixture-secret-key"
  end
end
