# frozen_string_literal: true

module HybridLoad
  module ConstMissingHook
    class << self
      attr_accessor :manifest
    end

    def const_missing(name)
      manifest = HybridLoad::ConstMissingHook.manifest
      cpath = manifest&.constant_path_for(self, name)

      if cpath && (path = manifest.path_for(cpath))
        require path
        return const_get(name, false) if const_defined?(name, false)
      elsif cpath && manifest&.namespace_path?(cpath)
        namespace = const_set(name, Module.new)
        return namespace
      elsif cpath && self != Object && (path = manifest.path_for(name.to_s))
        require path
        return Object.const_get(name, false) if Object.const_defined?(name, false)
      end

      super
    end
  end

  Module.prepend(ConstMissingHook) unless Module.ancestors.include?(ConstMissingHook)

  class Loader
    attr_reader :manifest

    def self.load(path)
      new(Manifest.load(path))
    end

    def initialize(manifest)
      @manifest = manifest
      @dirs = manifest.roots.dup
      @eager_load_exclusions = []
      @ignored_paths = []
      @setup = false
    end

    def dirs
      @dirs.dup
    end

    def push_dir(path, **)
      path = File.expand_path(path.to_s)
      @dirs << path unless @dirs.include?(path)
    end

    def do_not_eager_load(path)
      @eager_load_exclusions << File.expand_path(path.to_s)
    end

    def inflector
      @inflector
    end

    def inflector=(inflector)
      @inflector = inflector
    end

    def setup
      unless @dirs.sort == @manifest.roots.sort
        raise Manifest::Error, "manifest roots do not match configured autoload roots"
      end

      HybridLoad::ConstMissingHook.manifest = @manifest
      @manifest.install(exclude_roots: fallback_excluded_roots)
      @setup = true
      self
    end

    def eager_load
      raise Manifest::Error, "manifest loader has not been set up" unless @setup

      @manifest.eager_load(exclude_roots: @eager_load_exclusions)
      self
    end

    def preload(constants)
      raise Manifest::Error, "manifest loader has not been set up" unless @setup

      @manifest.preload(constants, exclude_roots: @eager_load_exclusions)
      self
    end

    def enable_reloading
      @reloading_enabled = true
      self
    end

    def reloading_enabled?
      @reloading_enabled == true
    end

    def ignore(paths)
      paths = Array(paths).map { |path| File.expand_path(path.to_s) }
      @ignored_paths.concat(paths).uniq!
      @manifest.ignore(paths)
      self
    end

    def fallback_loader
      nil
    end

    def logger=(_logger)
      self
    end

    def log!
      self
    end

    def tag=(_tag)
      self
    end

    def on_load(&_callback)
      # Rails registers a descendant-tracking callback here when reloading is
      # enabled. HybridLoad unloads managed constants from the manifest on
      # reload, so the callback is not needed for lifecycle correctness.
      self
    end

    def on_unload(&_callback)
      # Rails also registers an unload callback for Zeitwerk's lifecycle. The
      # manifest reload path removes managed constants directly.
      self
    end

    def reload
      raise Manifest::Error, "manifest loader has not been set up" unless @setup
      raise Manifest::Error, "manifest loader reloading is not enabled" unless reloading_enabled?

      unload_managed_constants
      @manifest = Manifest.new(
        roots: @manifest.roots,
        inflector: @inflector,
        ignore: @manifest.ignored_paths
      ).build
      @setup = false
      setup
      self
    end

    private
      def unload_managed_constants
        entries = @manifest.entries
        paths = entries.map { |entry| File.expand_path(entry.fetch("path")) }.to_set

        entries.sort_by { |entry| -entry.fetch("constant").count("::") }.each do |entry|
          remove_managed_constant(entry.fetch("constant"), entry.fetch("path"))
        end

        namespace_paths(entries).sort_by { |path| -path.count("::") }.each do |cpath|
          remove_synthetic_namespace(cpath)
        end

        $LOADED_FEATURES.delete_if do |feature|
          paths.include?(File.expand_path(feature))
        end
      end

      def remove_managed_constant(cpath, path)
        parent, name = resolve_parent_without_loading(cpath)
        return unless parent

        if (autoload_path = parent.autoload?(name))
          parent.send(:remove_const, name)
        elsif parent.const_defined?(name, false)
          source = parent.const_source_location(name, false)&.first
          if source && File.expand_path(source) == File.expand_path(path)
            parent.send(:remove_const, name)
          end
        end
      end

      def remove_synthetic_namespace(cpath)
        parent, name = resolve_parent_without_loading(cpath)
        return unless parent && parent.const_defined?(name, false)
        return if parent.autoload?(name)
        return if parent.const_source_location(name, false)

        parent.send(:remove_const, name)
      end

      def resolve_parent_without_loading(cpath)
        parts = cpath.split("::")
        name = parts.pop.to_sym
        parent = Object

        parts.each do |part|
          constant = part.to_sym
          return unless parent.const_defined?(constant, false)
          return if parent.autoload?(constant)

          parent = parent.const_get(constant, false)
        end

        [parent, name]
      end

      def namespace_paths(entries)
        entries.each_with_object(Set.new) do |entry, paths|
          parts = entry.fetch("constant").split("::")
          parts.pop
          parts.each_index { |index| paths << parts.first(index + 1).join("::") }
        end
      end

      def fallback_excluded_roots
        []
      end
  end
end
