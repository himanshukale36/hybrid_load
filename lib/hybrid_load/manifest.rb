# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "pathname"
require "set"
require "tempfile"

module HybridLoad
  class Manifest
    VERSION = 2
    LEGACY_VERSION = 1
    SUPPORTED_VERSIONS = [LEGACY_VERSION, VERSION].freeze
    SCHEMA = "hybrid_load_manifest"
    CONSTANT_NAME_PATTERN = /\A\p{Lu}[\p{L}\p{M}\p{N}_]*\z/u

    class Error < StandardError; end
    class UnsupportedLayout < Error; end
    class Conflict < Error; end

    attr_reader :roots, :entries, :digest, :ignored_paths, :owned_autoloads, :owned_namespaces,
      :shadowed, :fingerprint

    def self.build(path, roots:, inflector: nil, ignore: [])
      manifest = new(
        roots: roots,
        inflector: inflector,
        ignore: ignore,
      )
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
      unless SUPPORTED_VERSIONS.include?(payload["version"])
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
        version: payload.fetch("version"),
        base_dir: File.dirname(manifest_path)
      )
      manifest.validate!
      manifest
    rescue JSON::ParserError, KeyError => error
      raise Error, "invalid autoload manifest #{path}: #{error.message}"
    end

    def initialize(roots:, inflector: nil, ignore: [], entries: nil, digest: nil, shadowed: nil,
      fingerprint: nil, version: VERSION, base_dir: Dir.pwd)
      @base_dir = File.expand_path(base_dir.to_s)
      @version = version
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
      @owned_paths = Set.new
      @on_load_callbacks = []
      @on_unload_callbacks = []
      @notified_constants = Set.new
      @state_mutex = Mutex.new
      @installed = false
      @root_namespaces = {}
      @collapsed_paths = []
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

      path = File.expand_path(path.to_s)
      @base_dir = File.dirname(path)
      @version = VERSION
      refresh_digest
      validate!
      FileUtils.mkdir_p(File.dirname(path))
      payload = JSON.pretty_generate(
        "schema" => SCHEMA,
        "version" => @version,
        "roots" => serialized_paths(@roots),
        "ignore" => serialized_paths(@ignore),
        "shadowed" => serialized_paths(@shadowed),
        "digest" => @digest,
        "fingerprint" => @fingerprint,
        "entries" => serialized_entries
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

    def namespace_root!(path, namespace)
      root = resolve_path(path)
      prefix = namespace.name.to_s
      raise Error, "autoload root namespace must have a name" if prefix.empty?
      return self unless @roots.include?(root)
      if (existing = @root_namespaces[root])
        raise Error, "autoload root #{root} is already namespaced as #{existing}" unless existing == prefix
        return self
      end

      @root_namespaces[root] = prefix
      @entries.each do |entry|
        next unless entry["root"] == root

        entry["constant"] = "#{prefix}::#{entry.fetch("constant")}"
      end

      index_entries!
      refresh_digest
      self
    end

    def collapse(paths)
      collapsed_paths = Array(paths).map { |path| resolve_path(path) }.uniq
      @collapsed_paths |= collapsed_paths
      changed = false

      @entries.each do |entry|
        root = entry["root"] || @roots.find { |candidate| entry.fetch("path").start_with?("#{candidate}#{File::SEPARATOR}") }
        next unless root

        relative_directory = Pathname.new(File.dirname(entry.fetch("path"))).relative_path_from(Pathname.new(root)).to_s
        directory_parts = relative_directory == "." ? [] : relative_directory.split(File::SEPARATOR)
        next if directory_parts.empty?

        matching = collapsed_paths.filter do |collapsed_path|
          next unless collapsed_path == root || collapsed_path.start_with?("#{root}#{File::SEPARATOR}")
          next unless entry.fetch("path").start_with?("#{collapsed_path}#{File::SEPARATOR}")

          collapsed_relative = Pathname.new(collapsed_path).relative_path_from(Pathname.new(root)).to_s
          collapsed_parts = collapsed_relative == "." ? [] : collapsed_relative.split(File::SEPARATOR)
          !collapsed_parts.empty? && collapsed_parts.length <= directory_parts.length
        end
        next if matching.empty?

        namespace_parts = @root_namespaces.fetch(root, "").split("::").reject(&:empty?)
        remove_count = matching.map do |collapsed_path|
          relative = Pathname.new(collapsed_path).relative_path_from(Pathname.new(root)).to_s
          relative == "." ? 0 : relative.split(File::SEPARATOR).length
        end.max
        constant_parts = entry.fetch("constant").split("::")
        index = namespace_parts.length
        next if index + remove_count > constant_parts.length - 1

        constant_parts.slice!(index, remove_count)
        entry["constant"] = constant_parts.join("::")
        changed = true
      end

      return self unless changed

      index_entries!
      refresh_digest
      self
    end

    def validate!
      unless @digest.is_a?(String) && @digest.match?(/\A[0-9a-f]{64}\z/)
        raise Error, "invalid autoload manifest digest"
      end
      unless [digest_for(@entries), legacy_digest_for(@entries)].include?(@digest)
        raise Error, "autoload manifest digest does not match entries"
      end
      if @fingerprint && ![fingerprint_for, legacy_fingerprint_for].include?(@fingerprint)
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
      entries = @entries.reject { |entry| excluded_path?(entry, exclude_roots) }
      if @installed
        return self if @active_entries == entries

        raise Error, "manifest has already been installed"
      end

      @active_entries = entries
      @owned_autoloads = []
      @owned_namespaces = []
      @owned_paths = Set.new
      index_entries!
      HybridLoad::ConstMissingHook.register(self) if defined?(HybridLoad::ConstMissingHook)
      entries.sort_by { |entry| [entry.fetch("constant").count("::"), entry.fetch("constant")] }.each do |entry|
        install_manifest_entry(entry)
      end
      @installed = true

      self
    end

    def reset_runtime_state
      @state_mutex.synchronize do
        @owned_autoloads = []
        @owned_paths = Set.new
        @owned_namespaces = []
        @on_load_callbacks = []
        @on_unload_callbacks = []
        @notified_constants = Set.new
      end
      @active_entries = nil
      @installed = false
      index_entries!
      self
    end

    def eager_load(exclude_roots: [])
      @entries.reject { |entry| excluded_path?(entry, exclude_roots) }.each do |entry|
        load_constant(entry.fetch("constant"))
      end
      self
    end

    def preload(constants, exclude_roots: [])
      requested = Array(constants).map(&:to_s).reject(&:empty?).uniq
      requested.each do |cpath|
        entry = @entries_by_constant[cpath]
        raise Error, "constant is not present in the manifest: #{cpath}" unless entry
        raise Error, "constant belongs to an excluded root: #{cpath}" if excluded_path?(entry, exclude_roots)

        load_constant(cpath)
      end
      self
    end

    def path_for(cpath)
      entry = @entries_by_constant[cpath]
      entry && entry.fetch("path")
    end

    def managed_path?(path)
      @entries_by_path.key?(File.expand_path(path.to_s))
    end

    def owns_path?(path)
      expanded = File.expand_path(path.to_s)
      @state_mutex.synchronize { @owned_paths.include?(expanded) }
    end

    def record_fallback_load(cpath)
      path = path_for(cpath)
      return unless path

      @state_mutex.synchronize do
        return if @owned_autoloads.any? { |entry| entry.fetch("constant") == cpath }

        @owned_autoloads << { "constant" => cpath, "path" => path }
        @owned_paths << path
      end
    end

    def notify_loaded_path(path, fallback: false)
      expanded = File.expand_path(path.to_s)
      entry = @entries_by_path[expanded]
      return unless entry

      cpath = entry.fetch("constant")
      record_fallback_load(cpath) if fallback
      return unless @owned_autoloads.any? { |owned| owned.fetch("constant") == cpath }

      notify_loaded(cpath, load_constant(cpath))
    end

    def notify_loaded(cpath, value)
      path = path_for(cpath)
      callbacks = @state_mutex.synchronize do
        next [] unless @owned_autoloads.any? { |entry| entry.fetch("constant") == cpath }
        next [] if @notified_constants.include?(cpath)

        @notified_constants << cpath
        @on_load_callbacks.select do |registered_cpath, _callback|
          registered_cpath == :ANY || registered_cpath.to_s == cpath
        end
      end

      callbacks.each do |registered_cpath, callback|
        if registered_cpath == :ANY
          callback.call(cpath, value, path)
        else
          callback.call(value, path)
        end
      end
    end

    def notify_unloaded(cpath, value)
      path = path_for(cpath)
      callbacks = @state_mutex.synchronize do
        @on_unload_callbacks.select do |registered_cpath, _callback|
          registered_cpath == :ANY || registered_cpath.to_s == cpath
        end
      end
      callbacks.each do |registered_cpath, callback|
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
      @state_mutex.synchronize { @on_load_callbacks << [cpath, callback] if callback }
      self
    end

    def on_unload(cpath = :ANY, &callback)
      @state_mutex.synchronize { @on_unload_callbacks << [cpath, callback] if callback }
      self
    end

    def all_expected_cpaths
      result = @roots.to_h { |root| [root, root_namespace_cpath(root)] }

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
        parts.each_index do |index|
          result[File.join(root, *parts[0..index])] = directory_cpath_for(root, parts[0..index], constant)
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
      (parts.length).downto(1).map { |index| (parts[0, index] + [name.to_s]).join("::") }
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
      Digest::SHA256.hexdigest(JSON.generate(entries.map do |entry|
        entry.merge(
          "path" => serialized_path(entry.fetch("path")),
          "root" => entry["root"] && serialized_path(entry.fetch("root"))
        )
      end))
    end

    def legacy_digest_for(entries)
      Digest::SHA256.hexdigest(JSON.generate(entries))
    end

    def fingerprint_for
      Digest::SHA256.hexdigest(JSON.generate(
        "version" => @version,
        "roots" => serialized_paths(@roots),
        "ignore" => serialized_paths(@ignore),
        "shadowed" => serialized_paths(@shadowed),
        "entries" => serialized_entries
      ))
    end

    def legacy_fingerprint_for
      Digest::SHA256.hexdigest(JSON.generate(
        "version" => LEGACY_VERSION,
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

    def serialized_path(path)
      Pathname.new(path).relative_path_from(Pathname.new(@base_dir)).to_s
    end

    def serialized_entries
      @entries.map do |entry|
        entry.merge(
          "path" => serialized_path(entry.fetch("path")),
          "root" => entry["root"] && serialized_path(entry.fetch("root"))
        )
      end
    end

    def serialized_paths(paths)
      paths.map { |path| serialized_path(path) }
    end

    def root_namespace_cpath(root)
      prefix = @root_namespaces.fetch(root, "")
      prefix.empty? ? "Object" : prefix
    end

    def directory_cpath_for(root, relative_parts, constant)
      prefix = @root_namespaces.fetch(root, "").split("::").reject(&:empty?)
      collapsed_depth = collapsed_depth_for(root, relative_parts)
      count = prefix.length + relative_parts.length - collapsed_depth
      return root_namespace_cpath(root) if count <= prefix.length

      constant.split("::")[0, count].join("::")
    end

    def collapsed_depth_for(root, relative_parts)
      directory = File.join(root, *relative_parts)
      @collapsed_paths.filter_map do |collapsed|
        next unless directory == collapsed || directory.start_with?("#{collapsed}#{File::SEPARATOR}")

        relative = Pathname.new(collapsed).relative_path_from(Pathname.new(root)).to_s
        relative == "." ? 0 : relative.split(File::SEPARATOR).length
      end.max.to_i
    end

      def index_entries!
        entries = Array(@active_entries || @entries)
        @entries_by_constant = entries.to_h { |entry| [entry.fetch("constant"), entry] }
        @entries_by_path = entries.to_h { |entry| [entry.fetch("path"), entry] }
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

      def excluded_path?(entry, paths)
        entry_path = entry.fetch("path")
        paths.any? do |root|
          expanded = File.expand_path(root.to_s)
          entry_path == expanded || entry_path.start_with?("#{expanded}#{File::SEPARATOR}")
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
        @owned_paths << path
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
