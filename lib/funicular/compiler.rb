# frozen_string_literal: true

require "shellwords"

module Funicular
  class Compiler
    class NodeNotFoundError < StandardError; end
    class MrbcMissingError < StandardError; end
    class BuiltinCollisionError < StandardError; end

    # The top-level classes and modules of the bundled PicoRuby runtime,
    # written by `rake copy_wasm`. One line for each: `class Name Superclass`
    # or `module Name`.
    BUILTIN_CONSTANTS_FILE = File.expand_path("vendor/picoruby/BUILTIN_CONSTANTS", __dir__)

    # name => [kind, superclass name]. Empty when the list is not there.
    def self.builtin_constants(path = BUILTIN_CONSTANTS_FILE)
      table = {}
      return table unless File.exist?(path)

      File.foreach(path) do |line|
        kind, name, superclass = line.split
        table[name] = [kind, superclass] if kind == "class" || kind == "module"
      end
      table
    end

    # The top-level definitions in +files+ that the runtime refuses because
    # a built-in class or module has the name. One message for each.
    #
    #   class Task < Funicular::Model   # Task is built in, superclass Object
    #
    # compiles, and then fails in the browser with "superclass mismatch for
    # class Task". A definition that only opens the built-in again
    # (`class String`, `class Task < Object`) is not a problem. Without the
    # prism gem there is no check: the result is empty.
    def self.builtin_collisions(files, table = builtin_constants)
      return [] if table.empty?

      begin
        require "prism"
      rescue LoadError
        return []
      end

      problems = []
      files.each do |file|
        next unless File.file?(file)

        result = Prism.parse_file(file.to_s)
        # mrbc reports a syntax error better than this check can.
        next unless result.success?

        result.value.statements.body.each do |node|
          problem = builtin_collision(node, table)
          problems << "#{file}:#{node.location.start_line}: #{problem}" if problem
        end
      end
      problems
    end

    def self.builtin_collision(node, table)
      is_class = node.is_a?(Prism::ClassNode)
      return unless is_class || node.is_a?(Prism::ModuleNode)

      name = node.constant_path.slice.delete_prefix("::")
      kind, builtin_superclass = table[name]
      return unless kind

      if !is_class
        return if kind == "module"
        "module #{name}: #{name} is a built-in class of PicoRuby."
      elsif kind == "module"
        "class #{name}: #{name} is a built-in module of PicoRuby."
      elsif node.superclass
        superclass = node.superclass.slice.delete_prefix("::")
        return if superclass == builtin_superclass
        "class #{name} < #{superclass}: #{name} is a built-in class of PicoRuby " \
          "(superclass #{builtin_superclass})."
      end
    end
    private_class_method :builtin_collision

    # mrbc.js + mrbc.wasm bundled into the gem at build time by `rake copy_wasm`.
    MRBC_DIR = File.expand_path("vendor/mrbc", __dir__)
    MRBC_JS  = File.join(MRBC_DIR, "mrbc.js")

    # Ordered list of application source files under app/funicular/.
    # Order matters: models -> stores -> components -> initializer, so that
    # later files can reference classes defined earlier. Shared by the .mrb
    # compiler (client build) and the SSR runtime (server class loading).
    def self.source_files(source_dir)
      models_files = Dir.glob(File.join(source_dir, "models", "**", "*.rb")).sort
      stores_files = Dir.glob(File.join(source_dir, "stores", "**", "*.rb")).sort
      components_files = Dir.glob(File.join(source_dir, "components", "**", "*.rb")).sort
      initializer_files = Dir.glob(File.join(source_dir, "*_initializer.rb")).sort +
                          Dir.glob(File.join(source_dir, "initializer.rb")).sort

      models_files + stores_files + components_files + initializer_files
    end

    attr_reader :source_dir, :output_file, :debug_mode, :logger, :prepend_source_files

    def initialize(source_dir:, output_file:, debug_mode: false, logger: nil, prepend_source_files: [])
      @source_dir = source_dir
      @output_file = output_file
      @debug_mode = debug_mode
      @logger = logger
      @prepend_source_files = prepend_source_files.map(&:to_s)
    end

    def compile
      check_mrbc_availability!
      gather_source_files
      check_builtin_collisions!
      compile_to_mrb
    end

    private

    def check_builtin_collisions!
      problems = self.class.builtin_collisions(@source_files)
      return if problems.empty?

      # compile_to_mrb does not run, so its cleanup of the temp file
      # does not either.
      unless ENV['FUNICULAR_KEEP_TEMP']
        File.delete(@env_file) if @env_file && File.exist?(@env_file)
      end

      raise BuiltinCollisionError, <<~ERROR
        A class or module of the application has the name of a built-in one.
        The .mrb compiles, but the browser raises a TypeError when it loads.

        #{problems.map { |problem| "  #{problem}" }.join("\n")}

        Rename it, or put it in a module of the application:

          module MyApp
            class Task < Funicular::Model
            end
          end

        A renamed model keeps its table with `table_name "tasks"`.
      ERROR
    end

    def check_mrbc_availability!
      unless File.exist?(MRBC_JS)
        raise MrbcMissingError, <<~ERROR
          Vendored mrbc not found at #{MRBC_JS}.

          The funicular gem ships mrbc.js + mrbc.wasm inside the gem
          package. This file is missing, which likely means the gem was not
          installed correctly. Try reinstalling:

            bundle install --redownload

        ERROR
      end

      unless node_command
        raise NodeNotFoundError, <<~ERROR
          Node.js executable not found.

          Funicular compiles Ruby to .mrb using a WebAssembly build of mrbc
          which is run via Node.js. Please install Node.js and ensure `node`
          is on your PATH (or set the NODE environment variable).
        ERROR
      end
    end

    def node_command
      @node_command ||= ENV["NODE"] || which("node")
    end

    def which(cmd)
      ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).each do |dir|
        path = File.join(dir, cmd)
        return path if File.executable?(path) && !File.directory?(path)
      end
      nil
    end

    def gather_source_files
      all_files = self.class.source_files(source_dir)

      if all_files.empty?
        raise "No Ruby files found in #{source_dir}"
      end

      # Create a small temp file for ENV setting
      output_dir = File.dirname(output_file)
      FileUtils.mkdir_p(output_dir) unless Dir.exist?(output_dir)
      env_file = "#{output_file}.env.rb"
      File.open(env_file, "w") do |f|
        f.puts "ENV['FUNICULAR_ENV'] = '#{Rails.env}'"
      end

      @source_files = prepend_source_files + all_files
      @env_file = env_file
    end

    def log(message)
      if logger
        logger.info(message)
      else
        puts message
      end
    end

    def compile_to_mrb
      all_files = @source_files.dup
      all_files << @env_file if @env_file
      argv = [node_command, MRBC_JS]
      argv << "-g" if debug_mode
      argv += ["-o", output_file.to_s]
      argv += all_files.map(&:to_s)

      log "Compiling Funicular Ruby..."
      log "  Source: #{source_dir}" if source_dir
      log "  Input files:"
      all_files.each do |file|
        log "    - #{file}"
      end
      log "  Output: #{output_file}"
      log "  Debug mode: #{debug_mode}"
      log "  Files: #{all_files.size} files"

      result = system(*argv)

      unless result
        raise "Failed to compile with mrbc. Command: #{Shellwords.join(argv)}"
      end

      log "Successfully compiled to #{output_file}"
    ensure
      # Keep temp file for debugging - set FUNICULAR_KEEP_TEMP=1 to inspect temp file
      unless ENV['FUNICULAR_KEEP_TEMP']
        File.delete(@env_file) if @env_file && File.exist?(@env_file)
      end
    end
  end
end
