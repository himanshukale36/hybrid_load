# frozen_string_literal: true

module HybridLoad
  module ConstMissingHook
    class << self
      def register(manifest)
        manifests_mutex.synchronize do
          manifests << manifest unless manifests.include?(manifest)
        end
      end

      def unregister(manifest)
        manifests_mutex.synchronize { manifests.delete(manifest) }
      end

      def each_manifest
        manifests_snapshot.reverse_each { |manifest| yield manifest }
      end

      def constant_added(namespace, name)
        each_manifest { |manifest| manifest.constant_added(namespace, name) }
      end

      def manifest_for_file(path)
        expanded = File.expand_path(path.to_s)
        manifests_snapshot.reverse_each do |manifest|
          return manifest if manifest.owns_path?(expanded)
        end
        manifests_snapshot.reverse_each do |manifest|
          return manifest if manifest.managed_path?(expanded)
        end
        nil
      end

      def namespace_owned_by_other?(owner, parent, name, value)
        manifests_snapshot.any? do |manifest|
          manifest != owner && manifest.owned_namespaces.any? do |entry|
            entry.fetch("parent").equal?(parent) &&
              entry.fetch("name") == name &&
              entry.fetch("value").equal?(value)
          end
        end
      end

      private
        def manifests_snapshot
          manifests_mutex.synchronize { manifests.dup }
        end

        def manifests_mutex
          @manifests_mutex ||= Mutex.new
        end

        def manifests
          @manifests ||= []
        end
    end

    def const_missing(name)
      HybridLoad::ConstMissingHook.each_manifest do |manifest|
        manifest.constant_candidates_for(self, name).each do |cpath|
          next unless manifest.path_for(cpath) || manifest.namespace_path?(cpath)

          if (path = manifest.path_for(cpath))
            require path
            value = manifest.load_constant(cpath)
            manifest.record_fallback_load(cpath)
            manifest.notify_loaded(cpath, value)
            return value
          elsif manifest.namespace_path?(cpath)
            return manifest.materialize_namespace(cpath)
          end
        end
      end

      super
    end

    private
      def const_added(name)
        super if defined?(super)
        HybridLoad::ConstMissingHook.constant_added(self, name)
      end
  end

  Module.prepend(ConstMissingHook) unless Module.ancestors.include?(ConstMissingHook)

  module RequireHook
    def require(path)
      manifest = HybridLoad::ConstMissingHook.manifest_for_file(path)
      required = hybrid_load_original_require(path)
      manifest&.notify_loaded_path(path) if required
      required
    end
  end

  module RequireRelativeHook
    def require_relative(path)
      caller_path = caller_locations(1, 10).map(&:absolute_path).compact.find { |candidate| candidate != __FILE__ }
      resolved = if caller_path
        candidate = File.expand_path(path.to_s, File.dirname(caller_path))
        [candidate, "#{candidate}.rb", "#{candidate}.#{RbConfig::CONFIG.fetch("DLEXT", "so")}"].find { |file| File.file?(file) } || candidate
      end
      manifest = resolved && HybridLoad::ConstMissingHook.manifest_for_file(resolved)
      required = resolved ? require(resolved) : hybrid_load_original_require_relative(path)
      manifest&.notify_loaded_path(resolved, fallback: true) if required
      required
    end
  end

  unless Kernel.method_defined?(:hybrid_load_original_require)
    Kernel.send(:alias_method, :hybrid_load_original_require, :require)
    Kernel.send(:define_method, :require, RequireHook.instance_method(:require))
    Kernel.singleton_class.send(:alias_method, :hybrid_load_original_require, :require)
    Kernel.singleton_class.send(:define_method, :require, RequireHook.instance_method(:require))
  end

  unless Kernel.method_defined?(:hybrid_load_original_require_relative)
    Kernel.send(:alias_method, :hybrid_load_original_require_relative, :require_relative)
    Kernel.send(:define_method, :require_relative, RequireRelativeHook.instance_method(:require_relative))
    Kernel.singleton_class.send(:alias_method, :hybrid_load_original_require_relative, :require_relative)
    Kernel.singleton_class.send(:define_method, :require_relative, RequireRelativeHook.instance_method(:require_relative))
  end

  class Loader
    attr_reader :manifest, :root_mismatch

    def self.load(path)
      new(Manifest.load(path))
    end

    def initialize(manifest)
      @manifest = manifest
      @dirs = manifest.roots.dup
      @eager_load_exclusions = []
      @ignored_paths = []
      @load_callbacks = []
      @unload_callbacks = []
      @diagnostics = []
      @root_namespaces = {}
      @collapse_paths = []
      @setup = false
    end

    def dirs(ignored: false)
      return @dirs.dup if ignored

      @dirs.reject do |directory|
        @manifest.ignored_paths.any? do |ignored_path|
          directory == ignored_path || directory.start_with?("#{ignored_path}#{File::SEPARATOR}")
        end
      end
    end

    def push_dir(path, namespace: Object, **)
      raise Manifest::Error, "cannot add an autoload root after setup" if @setup

      unless namespace.is_a?(Module)
        raise Manifest::Error, "autoload root namespace must be a module or class"
      end

      path = File.expand_path(path.to_s)
      @dirs << path unless @dirs.include?(path)
      unless namespace == Object
        @root_namespaces[path] = namespace
        @manifest.namespace_root!(path, namespace)
      end
      self
    end

    def do_not_eager_load(path)
      @eager_load_exclusions << File.expand_path(path.to_s)
      self
    end

    def inflector
      @inflector
    end

    def inflector=(inflector)
      @inflector = inflector
    end

    def setup
      return self if @setup

      if @manifest.digest
        @manifest.validate!
        diagnose(:validate, entries: @manifest.entries.length)
      end
      configured = @dirs.sort
      manifest_roots = @manifest.roots.sort
      @root_mismatch = {
        configured: configured,
        manifest: manifest_roots,
        missing_from_manifest: configured - manifest_roots,
        missing_from_configuration: manifest_roots - configured,
      }
      unless configured == manifest_roots
        raise Manifest::Error, "manifest roots do not match configured autoload roots: #{@root_mismatch.inspect}"
      end

      @load_callbacks.each { |cpath, callback| @manifest.on_load(cpath, &callback) }
      @unload_callbacks.each { |cpath, callback| @manifest.on_unload(cpath, &callback) }
      install_diagnostics
      @manifest.install(exclude_roots: fallback_excluded_roots)
      HybridLoad::ConstMissingHook.register(@manifest)
      diagnose(:setup, roots: configured, entries: @manifest.entries.length)
      @setup = true
      self
    end

    def eager_load
      raise Manifest::Error, "manifest loader has not been set up" unless @setup

      @manifest.eager_load(exclude_roots: @eager_load_exclusions)
      diagnose(:eager_load, entries: @manifest.entries.length)
      self
    end

    def eager_load_dir(path)
      raise Manifest::Error, "manifest loader has not been set up" unless @setup

      directory = File.expand_path(path.to_s)
      raise Manifest::Error, "#{directory} is not a directory" unless File.directory?(directory)
      validate_managed_directory!(directory)
      entries = @manifest.entries.select do |entry|
        entry.fetch("path").start_with?("#{directory}#{File::SEPARATOR}") &&
          !excluded_path?(entry.fetch("path"))
      end

      entries.each { |entry| @manifest.load_constant(entry.fetch("constant")) }
      self
    end

    def eager_load_namespace(namespace)
      raise Manifest::Error, "manifest loader has not been set up" unless @setup
      unless namespace.is_a?(Module)
        raise Manifest::Error, "#{namespace.inspect} is not a class or module object"
      end

      return eager_load if namespace.equal?(Object)

      cpath = namespace.name
      return self unless cpath && !cpath.empty?

      @manifest.entries.each do |entry|
        constant = entry.fetch("constant")
        next unless constant == cpath || constant.start_with?("#{cpath}::")
        next if excluded_path?(entry.fetch("path"))

        @manifest.load_constant(constant)
      end
      self
    end

    def preload(constants)
      raise Manifest::Error, "manifest loader has not been set up" unless @setup

      @manifest.preload(constants, exclude_roots: @eager_load_exclusions)
      diagnose(:preload, constants: Array(constants).map(&:to_s))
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
      @logger = _logger
      self
    end

    def log!
      @logging = true
      self
    end

    def tag=(tag)
      @tag = tag
      self
    end

    def collapse(*paths)
      raise Manifest::Error, "cannot collapse a directory after setup" if @setup

      expanded_paths = paths.map { |path| File.expand_path(path.to_s) }
      @collapse_paths |= expanded_paths
      @manifest.collapse(expanded_paths)
      self
    end

    def diagnostics
      @diagnostics.map(&:dup)
    end

    def on_load(cpath = :ANY, &callback)
      @load_callbacks << [cpath, callback] if callback
      @manifest.on_load(cpath, &callback) if @setup && callback
      self
    end

    def on_unload(cpath = :ANY, &callback)
      @unload_callbacks << [cpath, callback] if callback
      @manifest.on_unload(cpath, &callback) if @setup && callback
      self
    end

    def all_expected_cpaths
      @manifest.all_expected_cpaths
    end

    def cpath_expected_at(path)
      @manifest.cpath_expected_at(path)
    end

    def unloadable_cpath?(cpath)
      @manifest.unloadable_cpath?(cpath)
    end

    def unloadable_cpaths
      @manifest.unloadable_cpaths
    end

    def __shadowed_file?(path)
      @manifest.__shadowed_file?(path)
    end

    def __shadowed_files
      @manifest.__shadowed_files
    end

    def reload
      raise Manifest::Error, "manifest loader has not been set up" unless @setup
      raise Manifest::Error, "manifest loader reloading is not enabled" unless reloading_enabled?

      replacement = Manifest.new(
        roots: @manifest.roots,
        inflector: @inflector,
        ignore: @manifest.ignored_paths
      ).build
      @root_namespaces.each { |path, namespace| replacement.namespace_root!(path, namespace) }
      replacement.collapse(@collapse_paths) unless @collapse_paths.empty?
      HybridLoad::ConstMissingHook.unregister(@manifest)
      unload_managed_constants
      @manifest = replacement
      @setup = false
      setup
      self
    end

    def unload
      raise Manifest::Error, "manifest loader has not been set up" unless @setup

      unload_managed_constants
      @setup = false
      HybridLoad::ConstMissingHook.unregister(@manifest)
      diagnose(:unload, entries: @manifest.entries.length)
      self
    end

    def unregister
      HybridLoad::ConstMissingHook.unregister(@manifest)
      self
    end

    private
      def unload_managed_constants
        @manifest.owned_autoloads.sort_by { |entry| -entry.fetch("constant").count("::") }.each do |entry|
          notify_unload(entry.fetch("constant"), entry.fetch("path"))
          remove_managed_constant(entry.fetch("constant"), entry.fetch("path"))
        end

        @manifest.owned_namespaces.sort_by { |entry| -entry.fetch("constant").count("::") }.each do |entry|
          remove_synthetic_namespace(entry)
        end

        paths = @manifest.owned_autoloads.map { |entry| File.expand_path(entry.fetch("path")) }.to_set
        $LOADED_FEATURES.delete_if do |feature|
          paths.include?(File.expand_path(feature))
        end
        @manifest.reset_runtime_state
        @diagnostic_manifest = nil
      end

      def notify_unload(cpath, path)
        parent, name = resolve_parent_without_loading(cpath)
        return unless parent && parent.const_defined?(name, false)
        return if parent.autoload?(name)

        @manifest.notify_unloaded(cpath, parent.const_get(name, false))
      end

      def remove_managed_constant(cpath, path)
        parent, name = resolve_parent_without_loading(cpath)
        return unless parent

        if (autoload_path = parent.autoload?(name))
          return unless File.expand_path(autoload_path) == File.expand_path(path)

          parent.send(:remove_const, name)
        elsif parent.const_defined?(name, false)
          source = parent.const_source_location(name, false)&.first
          if source && File.expand_path(source) == File.expand_path(path)
            parent.send(:remove_const, name)
          end
        end
      end

      def remove_synthetic_namespace(entry)
        parent = entry.fetch("parent")
        name = entry.fetch("name")
        value = entry.fetch("value")
        return unless parent.const_defined?(name, false)
        return if parent.autoload?(name)
        current = parent.const_get(name, false)
        return unless current.equal?(value)
        return if HybridLoad::ConstMissingHook.namespace_owned_by_other?(@manifest, parent, name, current)
        return unless current.constants(false).empty?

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

      def fallback_excluded_roots
        []
      end

      def validate_managed_directory!(directory)
        managed = @dirs.any? do |root|
          directory == root || directory.start_with?("#{root}#{File::SEPARATOR}")
        end
        ignored = @manifest.ignored_paths.any? do |path|
          directory == path || directory.start_with?("#{path}#{File::SEPARATOR}")
        end

        raise Manifest::Error, "I do not manage #{directory}" unless managed && !ignored
      end

      def excluded_path?(path)
        expanded = File.expand_path(path.to_s)
        @eager_load_exclusions.any? do |excluded|
          expanded == excluded || expanded.start_with?("#{excluded}#{File::SEPARATOR}")
        end
      end

      def install_diagnostics
        return if @diagnostic_manifest.equal?(@manifest)

        @manifest.on_load do |cpath, _value, path|
          diagnose(:load, constant: cpath, path: path)
        end
        @diagnostic_manifest = @manifest
      end

      def diagnose(event, details = {})
        record = { event: event, tag: @tag, at: Process.clock_gettime(Process::CLOCK_MONOTONIC) }.merge(details)
        @diagnostics << record
        @logger&.debug("HybridLoad #{record.inspect}") if @logging && @logger.respond_to?(:debug)
      end
  end
end
