# frozen_string_literal: true

require "rails"
require "hybrid_load"

unless ENV["HYBRID_LOAD_MODE"] == "zeitwerk"
  HybridLoad.enable!(manifest: ENV.fetch("HYBRID_LOAD_MANIFEST"))
end
