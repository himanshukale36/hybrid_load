# frozen_string_literal: true

require_relative "hybrid_load/manifest"
require_relative "hybrid_load/loader"

module HybridLoad
  def self.enable!(manifest:, preload: ENV["HYBRID_LOAD_PRELOAD"])
    require_relative "hybrid_load/rails_adapter"
    RailsAdapter.enable!(manifest: manifest, preload: preload)
  end
end
