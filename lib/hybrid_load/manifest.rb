# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "set"

module HybridLoad
  class Manifest
    VERSION = 1

    class Error < StandardError; end
    class UnsupportedLayout < Error; end
    class Conflict < Error; end

    attr_reader :roots, :entries, :digest, :ignored_paths

    def self.build(path, roots:, inflector: nil, ignore: [])
      manifest = new(roots: roots, inflector: inflector, ignore: ignore)
      manifest.build
      manifest.write(path)
      manifest
    end

    def self.load(path)
      payload = JSON.parse(File.read(path))
      unless payload["version"] == VERSION
        raise Error, "unsupported autoload manifest version: #{payload["version"].inspect}"
      end

      new(
        roots: payload.fetch("roots"),
        entries: payload.fetch("entries"),
        digest: payload.fetch("digest"),
        ignore: payload.fetch("ignore", [])
      )
    rescue JSON::ParserError, KeyError => error
      raise Error, "invalid autoload manifest #{path}: #{error.message}"
    end

    def initialize(roots:, inflector: nil, ignore: [], entries: nil, digest: nil)
      @roots = roots.map { |root| File.expand_path(root.to_s) }.uniq
      @root_set = @roots.to_set
      @inflector = inflector || ->(basename, _path) { basename.split("_").map(&:capitalize).join }
      @ignore = Array(ignore).map { |path| File.expand_path(path.to_s) }
      @ignored_paths = @ignore
      @entries = entries || []
      @digest = digest
      index_entries!
    end

    def build
      seen = {}
      @entries = []

      @roots.each do |root|
        raise Error, "autoload root does not exist: #{root}" unless File.directory?(root)

        visit(root, [], seen)
      end

      index_entries!
      refresh_digest
      self
    end

    def write(path)
      raise Error, "manifest has not been built" unless @digest

      path = File.expand_path(path.to_s)
      FileUtils.mkdir_p(File.dirname(path))
      temporary = "#{path}.#{Process.pid}.tmp"
      File.write(temporary, JSON.pretty_generate(
        "version" => VERSION,
        "roots" => @roots,
        "ignore" => @ignore,
        "digest" => @digest,
        "entries" => @entries
      ))
      FileUtils.mv(temporary, path)
      path
    ensure
      File.delete(temporary) if temporary && File.exist?(temporary)
    end

    def ignore(paths)
      @ignore.concat(Array(paths).map { |path| File.expand_path(path.to_s) }).uniq!
      @entries.reject! { |entry| ignored?(entry.fetch("path")) }
      @active_entries = nil
      index_entries!
      refresh_digest
      self
    end

    def install(exclude_roots: [])
      entries = @entries.reject { |entry| excluded_root?(entry, exclude_roots) }
      @active_entries = entries
      index_entries!
      top_level_constants = entries
        .filter_map { |entry| entry.fetch("constant") unless entry.fetch("constant").include?("::") }
        .to_set
      @shadowed_top_level_constants = entries
        .filter_map do |entry|
          cpath = entry.fetch("constant")
          next unless cpath.include?("::")
          next unless top_level_constants.include?(cpath.split("::").first)

          cpath.split("::").last
        end
        .to_set
      HybridLoad::ConstMissingHook.manifest = self if defined?(HybridLoad::ConstMissingHook)

      entries.sort_by { |entry| [entry.fetch("constant").count("::"), entry.fetch("constant")] }.each do |entry|
        install_manifest_entry(entry)
      end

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

    def namespace_path?(cpath)
      @namespace_paths.include?(cpath)
    end

    def constant_path_for(namespace, name)
      return name.to_s if namespace == Object

      prefix = namespace.name
      return unless prefix && !prefix.empty?

      [prefix, name].compact.join("::")
    end

    def load_constant(cpath)
      parent, name = resolve_constant_parent(cpath)
      parent.const_get(name, false)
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
        @digest = Digest::SHA256.hexdigest(JSON.generate(@entries))
      end

      def index_entries!
        entries = Array(@active_entries || @entries)
        @entries_by_constant = entries.to_h { |entry| [entry.fetch("constant"), entry] }
        @constant_parts = entries.to_h { |entry| [entry.fetch("constant"), entry.fetch("constant").split("::")] }
        @namespace_cache = {}
        @namespace_paths = entries.each_with_object(Set.new) do |entry, paths|
          parts = entry.fetch("constant").split("::")
          parts.pop
          parts.each_index { |index| paths << parts.first(index + 1).join("::") }
        end
      end

      def visit(directory, namespace, seen, root = directory)
        Dir.children(directory).sort.each do |basename|
          path = File.join(directory, basename)
          next if ignored?(path)
          next if basename.start_with?(".")

          if File.directory?(path)
            next if @root_set.include?(path)

            visit(path, namespace + [basename], seen, root)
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
              raise Conflict, "#{constant} is defined by both #{previous} and #{path}"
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

          if namespace.autoload?(constant)
            return nil
          elsif namespace.const_defined?(constant, false)
            namespace.const_get(constant, false)
          else
            namespace.const_set(constant, Module.new)
          end
        end

        [parent, name]
      end

      def install_manifest_entry(entry)
        cpath = entry.fetch("constant")
        return if !cpath.include?("::") && @shadowed_top_level_constants.include?(cpath)

        parent, name = parent_for_manifest(cpath)
        return unless parent

        path = entry.fetch("path")
        existing = parent.autoload?(name)
        return if existing
        return if parent.const_defined?(name, false)

        parent.autoload(name, path)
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
