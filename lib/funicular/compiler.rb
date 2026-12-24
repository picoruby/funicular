# frozen_string_literal: true

require "open3"
require "pathname"
require "shellwords"

module Funicular
  # app.mrb did not compile. +output+ is what mrbc wrote (the syntax
  # errors with their file and line), "" when mrbc did not run.
  class CompileError < RuntimeError
    attr_reader :output

    def initialize(message, output = "")
      super(message)
      @output = output.to_s
    end
  end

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

    # The directories of app/funicular/ that hold classes, in load order.
    SOURCE_GROUPS = %w[models stores components].freeze

    # Ordered list of application source files under app/funicular/.
    # Order matters: models -> stores -> components -> initializer, so that
    # later files can reference classes defined earlier. Shared by the .mrb
    # compiler (client build) and the SSR runtime (server class loading).
    #
    # In a group the order is the order of the paths, with one change: a
    # file comes after the files that define the superclass and the
    # included modules of its classes (see order_by_definition).
    def self.source_files(source_dir)
      files = SOURCE_GROUPS.flat_map { |group| order_by_definition(group_files(source_dir, group))[0] }
      files + initializer_files(source_dir)
    end

    # The files that need each other, so that no order loads them. One
    # Array of paths for each such circle; empty when there is none.
    def self.source_file_cycles(source_dir)
      SOURCE_GROUPS.flat_map { |group| order_by_definition(group_files(source_dir, group))[1] }
    end

    def self.group_files(source_dir, group)
      Dir.glob(File.join(source_dir, group, "**", "*.rb")).sort
    end
    private_class_method :group_files

    def self.initializer_files(source_dir)
      Dir.glob(File.join(source_dir, "*_initializer.rb")).sort +
        Dir.glob(File.join(source_dir, "initializer.rb")).sort
    end
    private_class_method :initializer_files

    # +files+ with each file after the files it needs at load time, and
    # the circles that were found: [ordered files, circles].
    #
    # The body of a class runs when the file loads, so these constants
    # must be there before it:
    # - the superclass (`class Panel < RequestPanel`)
    # - an argument of `include`, `extend` or `prepend` in the class body
    #
    # A constant in a method body is read when the method runs, and it
    # needs no order. A file that needs nothing keeps its place, so the
    # order of an application that loads today does not change.
    #
    # In a circle no order is right. The need that closes the circle is
    # ignored, and the circle is in the second value. Without the prism
    # gem the order is the order of +files+.
    def self.order_by_definition(files)
      return [files, []] if files.size < 2

      begin
        require "prism"
      rescue LoadError
        return [files, []]
      end

      scans = files.map { |file| scan_definitions(file) }
      owners = definition_owners(scans)
      needs = scans.each_with_index.map do |scan, index|
        scan[:needs].filter_map { |scopes, name| needed_file(owners, scan, scopes, name) }
                    .reject { |owner| owner == index }.uniq.sort
      end

      ordered = []
      cycles = []
      state = {}
      visit = lambda do |index, path|
        return if state[index] == :done

        if state[index] == :visiting
          cycles << path[path.index(index)..].map { |i| files[i] }
          return
        end
        state[index] = :visiting
        needs[index].each { |needed| visit.call(needed, path + [index]) }
        state[index] = :done
        ordered << files[index]
      end
      files.each_index { |index| visit.call(index, []) }
      [ordered, cycles]
    end

    # What a file defines and what its class bodies need:
    #   { defines: { "Docs::Panel" => has a superclass }, needs: [[scopes, name]] }
    # scopes are the full names of the classes and modules around the
    # need, the innermost first. Empty for a file with a syntax error.
    def self.scan_definitions(file)
      scan = { defines: {}, needs: [] }
      return scan unless File.file?(file)

      result = Prism.parse_file(file.to_s)
      return scan unless result.success?

      scan_statements(result.value.statements, [], scan)
      scan
    end
    private_class_method :scan_definitions

    def self.scan_statements(statements, scopes, scan)
      return unless statements.is_a?(Prism::StatementsNode)

      statements.body.each do |node|
        case node
        when Prism::ClassNode, Prism::ModuleNode
          scan_definition(node, scopes, scan)
        when Prism::CallNode
          next if scopes.empty? || node.receiver
          next unless %i[include extend prepend].include?(node.name)

          (node.arguments&.arguments || []).each do |argument|
            scan[:needs] << [scopes, argument.slice] if constant_node?(argument)
          end
        end
      end
    end
    private_class_method :scan_statements

    def self.scan_definition(node, scopes, scan)
      path = node.constant_path.slice
      name = if path.start_with?("::")
        path.delete_prefix("::")
      elsif scopes.empty?
        path
      else
        "#{scopes.first}::#{path}"
      end

      superclass = node.is_a?(Prism::ClassNode) ? node.superclass : nil
      scan[:defines][name] ||= false
      scan[:defines][name] = true if superclass
      scan[:needs] << [scopes, superclass.slice] if superclass && constant_node?(superclass)
      scan_statements(node.body, [name] + scopes, scan)
    end
    private_class_method :scan_definition

    def self.constant_node?(node)
      node.is_a?(Prism::ConstantReadNode) || node.is_a?(Prism::ConstantPathNode)
    end
    private_class_method :constant_node?

    # name => index of the file that defines it. For a class that several
    # files open, the file that names the superclass is the one.
    def self.definition_owners(scans)
      owners = {}
      with_superclass = {}
      scans.each_with_index do |scan, index|
        scan[:defines].each do |name, has_superclass|
          if !owners.key?(name) || (has_superclass && !with_superclass[name])
            owners[name] = index
          end
          with_superclass[name] ||= has_superclass
        end
      end
      owners
    end
    private_class_method :definition_owners

    # The index of the file that defines the constant +name+ as it is
    # read in +scopes+: the innermost scope first, the top level last. nil
    # for a constant that these files do not define (Funicular::Component)
    # or that the file itself defines.
    def self.needed_file(owners, scan, scopes, name)
      candidates = if name.start_with?("::")
        [name.delete_prefix("::")]
      else
        scopes.map { |scope| "#{scope}::#{name}" } + [name]
      end
      found = candidates.find { |candidate| owners.key?(candidate) }
      return nil unless found
      return nil if scan[:defines].key?(found)

      owners[found]
    end
    private_class_method :needed_file

    # +path+ as mrbc gets it when it runs in +base+: relative to +base+
    # when that is shorter, absolute otherwise (a file of a plugin gem,
    # or one on another drive).
    def self.short_path(path, base)
      absolute = File.expand_path(path.to_s)
      begin
        relative = Pathname.new(absolute).relative_path_from(Pathname.new(base)).to_s
      rescue ArgumentError
        return absolute
      end
      # mrbc reads a leading "-" as an option.
      relative = "./#{relative}" if relative.start_with?("-")
      relative.bytesize < absolute.bytesize ? relative : absolute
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

      self.class.source_file_cycles(source_dir).each do |cycle|
        log "Funicular: these files need each other at load time, so no order loads them " \
            "(a NameError in the browser): #{cycle.join(', ')}. " \
            "Move a superclass or an included module to a file of its own."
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

    # The directory mrbc runs in: the root of the Rails application when
    # the sources are below it (app/funicular/...), the source directory
    # otherwise.
    def base_dir
      source = File.expand_path(source_dir.to_s)
      root = defined?(::Rails) && ::Rails.respond_to?(:root) ? ::Rails.root : nil
      if root
        root = File.expand_path(root.to_s)
        return root if source == root || source.start_with?(root + File::SEPARATOR)
      end
      source
    end

    def compile_to_mrb
      all_files = @source_files.dup
      # The environment file loads first: a file of the application can
      # call Funicular.env as it loads (Funicular.start in an initializer),
      # and Funicular.env keeps the first value that it reads.
      all_files.unshift(@env_file) if @env_file
      # mrbc gets short paths. Its JavaScript loader copies every
      # argument onto the stack of the wasm, so the absolute paths of a
      # few hundred files alone can overflow it.
      base = base_dir
      argv = [node_command, MRBC_JS]
      argv << "-g" if debug_mode
      argv += ["-o", self.class.short_path(output_file, base)]
      argv += all_files.map { |file| self.class.short_path(file, base) }

      log "Compiling Funicular Ruby..."
      log "  Source: #{source_dir}" if source_dir
      log "  Input files:"
      all_files.each do |file|
        log "    - #{file}"
      end
      log "  Output: #{output_file}"
      log "  Debug mode: #{debug_mode}"
      log "  Files: #{all_files.size} files"

      # The output of mrbc is kept: the development error page shows it
      # (PicorubyHelper#picoruby_include_tag). It goes to the log as
      # before.
      command = "Command (in #{base}): #{Shellwords.join(argv)}"
      begin
        output, status = Open3.capture2e(*argv, chdir: base)
      rescue SystemCallError => e
        raise CompileError.new("Failed to compile with mrbc: #{e.message}. #{command}")
      end
      output.each_line { |line| log line.chomp }

      unless status.success?
        raise CompileError.new("Failed to compile with mrbc. #{command}", output)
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
