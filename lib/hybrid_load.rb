# frozen_string_literal: true

require_relative "hybrid_load/manifest"
require_relative "hybrid_load/loader"

require_relative "hybrid_load/railtie" if defined?(Rails::Railtie)

module HybridLoad
  VERSION = "0.2.0"

  def self.enable!(manifest:, preload: ENV["HYBRID_LOAD_PRELOAD"])
    require_relative "hybrid_load/rails_adapter"
    RailsAdapter.enable!(manifest: manifest, preload: preload)
    require_relative "hybrid_load/railtie" if defined?(Rails::Railtie) && !defined?(HybridLoad::Railtie)
  end
end
