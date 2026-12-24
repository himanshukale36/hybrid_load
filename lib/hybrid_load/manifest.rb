# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "set"
require "tempfile"

module HybridLoad
  class Manifest
    VERSION = 1
    SCHEMA = "hybrid_load_manifest"
    CONSTANT_NAME_PATTERN = /\A\p{Lu}[\p{L}\p{M}\p{N}_]*\z/u

    class Error < StandardError; end
    class UnsupportedLayout < Error; end
    class Conflict < Error; end

    attr_reader :roots, :entries, :digest, :ignored_paths, :owned_autoloads, :owned_namespaces,
      :shadowed, :fingerprint

    def self.build(path, roots:, inflector: nil, ignore: [])
      manifest = new(roots: roots, inflector: inflector, ignore: ignore)
      manifest.build
      manifest.write(path)
      manifest
    end

    def self.load(path)
      manifest_path = File.expand_path(path.to_s)
      payload = JSON.parse(File.read(manifest_path))
      unless payload.is_a?(Hash)
        raise Error, "invalid autoload manifest #{path}: expected an object"
      end
      unless payload["version"] == VERSION
        raise Error, "unsupported autoload manifest version: #{payload["version"].inspect}"
      end
      unless payload["schema"].nil? || payload["schema"] == SCHEMA
        raise Error, "invalid autoload manifest #{path}: unsupported schema"
      end

      manifest = new(
        roots: payload.fetch("roots"),
        entries: payload.fetch("entries"),
        digest: payload.fetch("digest"),
        ignore: payload.fetch("ignore", []),
        shadowed: payload.fetch("shadowed", []),
        fingerprint: payload["fingerprint"],
        base_dir: File.dirname(manifest_path)
      )
      manifest.validate!
      manifest
    rescue JSON::ParserError, KeyError => error
      raise Error, "invalid autoload manifest #{path}: #{error.message}"
    end

    def initialize(roots:, inflector: nil, ignore: [], entries: nil, digest: nil, shadowed: nil,
      fingerprint: nil, base_dir: Dir.pwd)
      @base_dir = File.expand_path(base_dir.to_s)
      @roots = roots.map { |root| resolve_path(root) }.uniq
      @root_set = @roots.to_set
      @inflector = inflector || ->(basename, _path) { basename.split("_").map(&:capitalize).join }
      @ignore = Array(ignore).map { |path| resolve_path(path) }
      @ignored_paths = @ignore
      @entries = Array(entries).map { |entry| normalize_entry(entry) }
      @digest = digest
      @fingerprint = fingerprint
      @shadowed = Array(shadowed).map { |path| resolve_path(path) }
      @owned_autoloads = []
      @owned_namespaces = []
      @on_load_callbacks = []
      @on_unload_callbacks = []
      @notified_constants = Set.new
      @installed = false
      index_entries!
    end

    def build
      seen = {}
      @entries = []
      @shadowed = []

      @roots.each do |root|
        raise Error, "autoload root does not exist: #{root}" unless File.directory?(root)

        visit(root, [], seen, Set.new)
      end

      index_entries!
      refresh_digest
      validate!
      self
    end

    def write(path)
      raise Error, "manifest has not been built" unless @digest
      validate!

      path = File.expand_path(path.to_s)
      FileUtils.mkdir_p(File.dirname(path))
      payload = JSON.pretty_generate(
        "schema" => SCHEMA,
        "version" => VERSION,
        "roots" => @roots,
        "ignore" => @ignore,
        "shadowed" => @shadowed,
        "digest" => @digest,
        "fingerprint" => @fingerprint,
        "entries" => @entries
      )
      temporary = Tempfile.new([File.basename(path), ".tmp"], File.dirname(path))
      temporary.binmode
      temporary.write(payload)
      temporary.flush
      temporary.fsync
      mode = if File.exist?(path)
        File.stat(path).mode & 0o777
      else
        0o644
      end
      File.chmod(mode, temporary.path)
      temporary.close
      File.rename(temporary.path, path)
      temporary = nil
      path
    ensure
      if temporary
        temporary.close! if temporary.respond_to?(:close!)
      end
    end

    def ignore(paths)
      @ignore.concat(Array(paths).map { |path| resolve_path(path) }).uniq!
      @entries.reject! { |entry| ignored?(entry.fetch("path")) }
      @active_entries = nil
      index_entries!
      refresh_digest
      self
    end

    def validate!
      unless @digest.is_a?(String) && @digest.match?(/\A[0-9a-f]{64}\z/)
        raise Error, "invalid autoload manifest digest"
      end
      unless @digest == digest_for(@entries)
        raise Error, "autoload manifest digest does not match entries"
      end
      if @fingerprint && @fingerprint != fingerprint_for
        raise Error, "autoload manifest fingerprint does not match configuration"
      end

      constants = @entries.map { |entry| entry.fetch("constant") }
      unless constants.all? do |constant|
        !constant.empty? && constant.split("::", -1).all? { |part| part.match?(CONSTANT_NAME_PATTERN) }
      end
        raise Error, "autoload manifest contains an invalid constant path"
      end
      if constants.uniq.length != constants.length
        raise Error, "autoload manifest contains duplicate constant paths"
      end

      validate_paths!
      self
    end

    def install(exclude_roots: [])
      entries = @entries.reject { |entry| excluded_root?(entry, exclude_roots) }
      if @installed
        return self if @active_entries == entries

        raise Error, "manifest has already been installed"
      end

      @active_entries = entries
      @owned_autoloads = []
      @owned_namespaces = []
      index_entries!
      HybridLoad::ConstMissingHook.register(self) if defined?(HybridLoad::ConstMissingHook)
      entries.sort_by { |entry| [entry.fetch("constant").count("::"), entry.fetch("constant")] }.each do |entry|
        install_manifest_entry(entry)
      end
      @installed = true

      self
    end

    def reset_runtime_state
      @owned_autoloads = []
      @owned_namespaces = []
      @on_load_callbacks = []
      @on_unload_callbacks = []
      @notified_constants = Set.new
      @active_entries = nil
      @installed = false
      index_entries!
      self
    end

    def eager_load(exclude_roots: [])
      @entries.reject { |entry| excluded_root?(entry, exclude_roots) }.each do |entry|
        load_constant(entry.fetch("constant"))
      end
      self
    end

    def preload(constants, exclude_roots: [])
      requested = Array(constants).map(&:to_s).reject(&:empty?).uniq
      requested.each do |cpath|
        entry = @entries_by_constant[cpath]
        raise Error, "constant is not present in the manifest: #{cpath}" unless entry
        raise Error, "constant belongs to an excluded root: #{cpath}" if excluded_root?(entry, exclude_roots)

        load_constant(cpath)
      end
      self
    end

    def path_for(cpath)
      entry = @entries_by_constant[cpath]
      entry && entry.fetch("path")
    end

    def managed_path?(path)
      expanded = File.expand_path(path.to_s)
      @entries.any? { |entry| entry.fetch("path") == expanded }
    end

    def record_fallback_load(cpath)
      path = path_for(cpath)
      return unless path
      return if @owned_autoloads.any? { |entry| entry.fetch("constant") == cpath }

      @owned_autoloads << { "constant" => cpath, "path" => path }
    end

    def notify_loaded_path(path, fallback: false)
      expanded = File.expand_path(path.to_s)
      entry = @entries.find { |candidate| candidate.fetch("path") == expanded }
      return unless entry

      cpath = entry.fetch("constant")
      record_fallback_load(cpath) if fallback
      return unless @owned_autoloads.any? { |owned| owned.fetch("constant") == cpath }

      notify_loaded(cpath, load_constant(cpath))
    end

    def notify_loaded(cpath, value)
      return unless @owned_autoloads.any? { |entry| entry.fetch("constant") == cpath }

      path = path_for(cpath)
      return if @notified_constants.include?(cpath)

      @notified_constants << cpath
      @on_load_callbacks.each do |registered_cpath, callback|
        next unless registered_cpath == :ANY || registered_cpath.to_s == cpath

        if registered_cpath == :ANY
          callback.call(cpath, value, path)
        else
          callback.call(value, path)
        end
      end
    end

    def notify_unloaded(cpath, value)
      path = path_for(cpath)
      @on_unload_callbacks.each do |registered_cpath, callback|
        next unless registered_cpath == :ANY || registered_cpath.to_s == cpath

        if registered_cpath == :ANY
          callback.call(cpath, value, path)
        else
          callback.call(value, path)
        end
      end
    end

    def namespace_path?(cpath)
      @namespace_paths.include?(cpath)
    end

    def constant_added(namespace, name)
      cpath = constant_path_for(namespace, name)
      return unless cpath
      return unless path_for(cpath) || namespace_path?(cpath)
      return if namespace.autoload?(name.to_sym)

      value = namespace.const_get(name, false)
      install_children(cpath, value) if value.is_a?(Module)
    rescue NameError
      nil
    end

    def on_load(cpath = :ANY, &callback)
      @on_load_callbacks << [cpath, callback] if callback
      self
    end

    def on_unload(cpath = :ANY, &callback)
      @on_unload_callbacks << [cpath, callback] if callback
      self
    end

    def all_expected_cpaths
      result = @roots.to_h { |root| [root, "Object"] }

      @entries.each do |entry|
        path = entry.fetch("path")
        constant = entry.fetch("constant")
        result[path] = constant
        root = entry.fetch("root") || @roots.find { |candidate| path.start_with?("#{candidate}#{File::SEPARATOR}") }
        next unless root

        directory = File.dirname(path)
        next if directory == root

        relative_directory = directory.delete_prefix("#{root}#{File::SEPARATOR}")

        parts = relative_directory.split(File::SEPARATOR)
        namespace_parts = constant.split("::")[0, parts.length]
        parts.each_index do |index|
          result[File.join(root, *parts[0..index])] = namespace_parts[0..index].join("::")
        end
      end

      result
    end

    def cpath_expected_at(path)
      abspath = File.expand_path(path.to_s)
      raise Error, "#{abspath} does not exist" unless File.exist?(abspath)
      return if ignored?(abspath)

      all_expected_cpaths[abspath]
    end

    def unloadable_cpath?(cpath)
      unloadable_cpaths.include?(cpath.to_s)
    end

    def unloadable_cpaths
      @owned_autoloads.map { |entry| entry.fetch("constant") }
    end

    def __shadowed_file?(path)
      @shadowed.include?(resolve_path(path))
    end

    def __shadowed_files
      @shadowed.dup
    end

    def constant_path_for(namespace, name)
      return name.to_s if namespace == Object

      prefix = namespace.name
      return unless prefix && !prefix.empty?

      [prefix, name].compact.join("::")
    end

    def constant_candidates_for(namespace, name)
      return [name.to_s] if namespace == Object

      prefix = namespace.name
      return [name.to_s] unless prefix && !prefix.empty?

      parts = prefix.split("::")
      (parts.length).downto(1).map { |index| (parts[0, index] + [name.to_s]).join("::") } + [name.to_s]
    end

    def materialize_namespace(cpath)
      parts = cpath.split("::")
      name = parts.pop.to_sym
      parent = parts.inject(Object) do |namespace, part|
        constant = part.to_sym
        return if namespace.autoload?(constant)
        namespace.const_get(constant, false)
      end

      return parent.const_get(name, false) if parent.const_defined?(name, false)

      value = Module.new
      parent.const_set(name, value)
      @owned_namespaces << {
        "constant" => cpath,
        "parent" => parent,
        "name" => name,
        "value" => value,
      }
      value
    end

    def install_children(cpath, namespace)
      @entries.each do |entry|
        constant = entry.fetch("constant")
        next unless constant.start_with?("#{cpath}::")
        next unless constant.delete_prefix("#{cpath}::").count("::").zero?

        install_manifest_entry(entry, parent: namespace)
      end
      namespace
    end

    def load_constant(cpath)
      parent, name = resolve_constant_parent(cpath)
      loaded_fallback = false
      unless parent.const_defined?(name, false)
        path = path_for(cpath)
        raise NameError.new("uninitialized constant #{cpath}", name) unless path

        require path
        loaded_fallback = true
      end

      unless parent.const_defined?(name, false)
        raise NameError.new("uninitialized constant #{cpath}", name)
      end

      value = parent.const_get(name, false)
      if loaded_fallback
        record_fallback_load(cpath)
        notify_loaded(cpath, value)
      end
      value
    end

    private
      def resolve_constant_parent(cpath)
        parts = (@constant_parts[cpath] || cpath.split("::")).dup
        name = parts.pop
        prefix = []
        parent = parts.inject(Object) do |namespace, part|
          prefix << part
          namespace_path = prefix.join("::")
          @namespace_cache[namespace_path] ||= namespace.const_get(part, false)
        end
        [parent, name]
      end

      def refresh_digest
        @digest = digest_for(@entries)
        @fingerprint = fingerprint_for
      end

    def digest_for(entries)
      Digest::SHA256.hexdigest(JSON.generate(entries))
    end

    def fingerprint_for
      Digest::SHA256.hexdigest(JSON.generate(
        "version" => VERSION,
        "roots" => @roots,
        "ignore" => @ignore,
        "shadowed" => @shadowed,
        "entries" => @entries
      ))
    end

    def resolve_path(path)
      value = path.to_s
      File.expand_path(value, @base_dir)
    end

    def normalize_entry(entry)
      unless entry.is_a?(Hash)
        raise Error, "invalid autoload manifest entry"
      end

      normalized = entry.transform_keys(&:to_s)
      normalized["constant"] = normalized.fetch("constant").to_s
      normalized["path"] = resolve_path(normalized.fetch("path"))
      normalized["root"] = resolve_path(normalized["root"]) if normalized["root"]
      normalized
    rescue KeyError => error
      raise Error, "invalid autoload manifest entry: #{error.message}"
    end

    def validate_paths!
      root_realpaths = @roots.map do |root|
        raise Error, "autoload root does not exist: #{root}" unless File.directory?(root)

        File.realpath(root)
      end

      @entries.each do |entry|
        path = entry.fetch("path")
        unless File.file?(path)
          raise Error, "autoload source file does not exist: #{path}"
        end

        realpath = File.realpath(path)
        unless root_realpaths.any? { |root| realpath == root || realpath.start_with?("#{root}#{File::SEPARATOR}") }
          raise Error, "autoload source escapes configured roots: #{path}"
        end
      end
    end

      def index_entries!
        entries = Array(@active_entries || @entries)
        @entries_by_constant = entries.to_h { |entry| [entry.fetch("constant"), entry] }
        @constant_parts = entries.to_h { |entry| [entry.fetch("constant"), entry.fetch("constant").split("::")] }
        @namespace_cache = {}
        @namespace_directories = {}
        @namespace_paths = entries.each_with_object(Set.new) do |entry, paths|
          parts = entry.fetch("constant").split("::")
          parts.pop
          parts.each_index { |index| paths << parts.first(index + 1).join("::") }

          path = entry.fetch("path")
          root = entry["root"] || @roots.find { |candidate| path.start_with?("#{candidate}#{File::SEPARATOR}") }
          next unless root

          directory = File.dirname(path)
          relative = directory.delete_prefix("#{root}#{File::SEPARATOR}")
          next if relative == "." || relative == directory

          relative_parts = relative.split(File::SEPARATOR)
          relative_parts.each_index do |index|
            cpath = parts.first(index + 1).join("::")
            @namespace_directories[cpath] ||= File.join(root, *relative_parts[0..index])
          end
        end
      end

      def visit(directory, namespace, seen, visited_directories, root = directory)
        real_directory = File.realpath(directory)
        real_root = File.realpath(root)
        unless real_directory == real_root || real_directory.start_with?("#{real_root}#{File::SEPARATOR}")
          raise UnsupportedLayout, "autoload directory escapes its root through a symlink: #{directory}"
        end
        if visited_directories.include?(real_directory)
          raise UnsupportedLayout, "autoload directory is visited more than once: #{directory}"
        end
        visited_directories << real_directory

        Dir.children(directory).sort.each do |basename|
          path = File.join(directory, basename)
          next if ignored?(path)
          next if basename.start_with?(".")

          if File.directory?(path)
            next if @root_set.include?(path)

            visit(path, namespace + [basename], seen, visited_directories, root)
          elsif basename.end_with?(".rb")
            basename_without_extension = basename.delete_suffix(".rb")
            constant = (namespace + [basename_without_extension]).map do |part|
              if @inflector.respond_to?(:call)
                @inflector.call(part, path)
              else
                @inflector.camelize(part, path)
              end
            end.join("::")

            sibling_directory = File.join(directory, basename_without_extension)
            if (previous = seen[constant])
              @shadowed << File.expand_path(path)
              next
            end

            seen[constant] = path
            @entries << {
              "constant" => constant,
              "path" => File.expand_path(path),
              "root" => root,
              "explicit_namespace" => File.directory?(sibling_directory),
            }
          end
        end
      end

      def ignored?(path)
        @ignore.any? { |ignored| path == ignored || path.start_with?("#{ignored}#{File::SEPARATOR}") }
      end

      def excluded_root?(entry, roots)
        roots.any? do |root|
          entry_root = entry["root"] || @roots.find { |candidate| entry.fetch("path").start_with?("#{candidate}#{File::SEPARATOR}") }
          entry_root == root
        end
      end

      def parent_for_manifest(cpath)
        parts = cpath.split("::")
        name = parts.pop.to_sym
        prefixes = []

        parent = parts.inject(Object) do |namespace, part|
          prefixes << part
          constant = part.to_sym
          prefix = prefixes.join("::")

          return nil if path_for(prefix)
          if namespace.autoload?(constant)
            return nil
          elsif namespace.const_defined?(constant, false)
            namespace.const_get(constant, false)
          elsif (directory = @namespace_directories[prefix])
            value = Module.new
            namespace.const_set(constant, value)
            @owned_namespaces << {
              "constant" => prefix,
              "parent" => namespace,
              "name" => constant,
              "value" => value,
            }
            value
          else
            value = Module.new
            namespace.const_set(constant, value)
            @owned_namespaces << {
              "constant" => prefix,
              "parent" => namespace,
              "name" => constant,
              "value" => value,
            }
            value
          end
        end

        [parent, name]
      end

      def install_manifest_entry(entry, parent: nil)
        cpath = entry.fetch("constant")

        parent, name = parent ? [parent, cpath.split("::").last.to_sym] : parent_for_manifest(cpath)
        return unless parent

        path = entry.fetch("path")
        existing = parent.autoload?(name)
        return if existing
        return if parent.const_defined?(name, false)

        parent.autoload(name, path)
        @owned_autoloads << { "constant" => cpath, "path" => path }
      end

      def ensure_namespace(cpath)
        cpath.split("::").inject(Object) do |namespace, part|
          name = part.to_sym
          if namespace.const_defined?(name, false)
            value = namespace.const_get(name, false)
            raise Conflict, "#{cpath} has a non-module namespace at #{part}" unless value.is_a?(Module)

            value
          else
            namespace.const_set(name, Module.new)
          end
        end
      end

  end
end
