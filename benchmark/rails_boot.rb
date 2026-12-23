# frozen_string_literal: true

app_root = ENV.fetch("RAILS_APP_ROOT")
mode = ENV.fetch("HYBRID_LOAD_MODE", "zeitwerk")

ENV["RAILS_ENV"] ||= ENV.fetch("HYBRID_LOAD_RAILS_ENV", "production")
require "dotenv"
Dotenv.load(File.join(app_root, ".env.development"))
ENV["PROTOCOL"] ||= "http"
ENV["DOMAIN"] ||= "localhost"
ENV["ASSET_DOMAIN"] ||= "localhost"
ENV["MEMCACHE_SERVERS"] ||= "127.0.0.1:11211"
ENV["REVISION"] ||= "hybrid-load-benchmark"

require File.join(app_root, "config", "boot")

if mode == "hybrid_load"
  require "hybrid_load"
  HybridLoad.enable!(
    manifest: ENV.fetch("HYBRID_LOAD_MANIFEST"),
    preload: ENV["HYBRID_LOAD_PRELOAD"]
  )
end

require File.join(app_root, "config", "environment")
