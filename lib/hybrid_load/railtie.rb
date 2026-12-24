# frozen_string_literal: true

require "rails/railtie"

module HybridLoad
  class Railtie < Rails::Railtie
    rake_tasks do
      load File.expand_path("../tasks/hybrid_load.rake", __dir__)
    end
  end
end
