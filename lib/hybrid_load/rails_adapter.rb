# frozen_string_literal: true

module HybridLoad
  module RailsAdapter
    def self.enable!(manifest:, preload: nil)
      require "rails/autoloaders"

      preload = Array(preload.to_s.split(",")).map(&:strip).reject(&:empty?) unless preload.is_a?(Array)

      unless @hybrid_boot_installed
        require "rails/application" unless defined?(Rails::Application)
        Rails::Application.initializer("hybrid_load.hybrid_boot", before: :eager_load!) do |app|
          app.config.eager_load = false
        end
        Rails::Application.initializer("hybrid_load.hybrid_preload") do |app|
          app.config.after_initialize do
            Rails.autoloaders.main.preload(preload) unless preload.empty?
          end
        end
        @hybrid_boot_installed = true
      end

      path = File.expand_path(manifest.to_s)
      if @installed
        return true if @manifest_path == path

        raise HybridLoad::Manifest::Error, "HybridLoad is already enabled with #{@manifest_path}"
      end

      loader_path = path
      patch = Module.new do
        define_method(:initialize) do |*args|
          super(*args)
          @main = HybridLoad::Loader.load(loader_path)
          @main.tag = "rails.main"
          if @main.respond_to?(:inflector=) && defined?(Rails::Autoloaders::Inflector)
            @main.inflector = Rails::Autoloaders::Inflector
          end
        end
      end

      Rails::Autoloaders.prepend(patch)
      @installed = true
      @manifest_path = path
      true
    end
  end
end
