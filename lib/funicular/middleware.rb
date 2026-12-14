# frozen_string_literal: true

module Funicular
  class Middleware
    class << self
      # last_signature: the sources of the last compile that was tried,
      # whether it passed or failed (see source_signature).
      # last_output_mtime: the mtime of app.mrb when it was last looked at.
      # last_error: the exception of the last compile, nil when it passed.
      # The view helper raises it on a page that loads Funicular.
      attr_accessor :last_signature, :last_output_mtime, :last_error, :compiling, :mutex

      def reset!
        @last_error = nil
        @last_signature = nil
        @last_output_mtime = nil
        @compiling = false
        @mutex = Mutex.new
      end
    end

    # Initialize class state
    reset!

    def initialize(app)
      @app = app
      @source_dir = Rails.root.join("app", "funicular")
      @output_file = Rails.root.join("app", "assets", "builds", "app.mrb")
    end

    def call(env)
      recompile_if_needed if should_check_recompile?
      @app.call(env)
    end

    private

    def should_check_recompile?
      Rails.env.development? && Dir.exist?(@source_dir)
    end

    def recompile_if_needed
      signature = source_signature

      # Skip if already compiling or if no changes detected
      return if self.class.compiling
      if signature == self.class.last_signature
        sweep_if_output_changed
        return
      end

      self.class.mutex.synchronize do
        # Double-check inside the lock
        return if self.class.compiling
        return if signature == self.class.last_signature

        self.class.compiling = true
      end

      begin
        Rails.logger.info "Funicular: Source files changed, recompiling..."
        plugin_registry = build_plugins
        if Dir.exist?(@source_dir)
          compiler = Compiler.new(
            source_dir: @source_dir,
            output_file: @output_file,
            debug_mode: true,
            logger: Rails.logger,
            prepend_source_files: plugin_registry.local_source_files
          )
          compiler.compile
        end
        self.class.last_error = nil
        invalidate_asset_pipeline_cache
      rescue => e
        self.class.last_error = e
        Rails.logger.error "Funicular compilation failed: #{e.message}"
      ensure
        # A failure is remembered too. The same sources fail the same
        # way, so the next compile waits for a change: a compile on every
        # request made each of them slow.
        self.class.last_signature = signature
        self.class.last_output_mtime = output_mtime
        self.class.compiling = false
      end
    end

    # app.mrb changed and this middleware did not write it (a
    # `rake funicular:compile` by hand): the asset pipeline still has the
    # old fingerprint.
    def sweep_if_output_changed
      current = output_mtime
      return if current == self.class.last_output_mtime

      self.class.last_output_mtime = current
      invalidate_asset_pipeline_cache
    end

    def output_mtime
      File.exist?(@output_file) ? File.mtime(@output_file) : nil
    end

    # Force the asset pipeline to drop its cached fingerprint for app.mrb.
    #
    # Propshaft caches Asset instances (and memoizes #digest / #compiled_content)
    # in LoadPath, and only refreshes them when its file watcher detects a change
    # in a file whose extension is registered in Mime::EXTENSION_LOOKUP. The .mrb
    # extension is not registered there, so when funicular rewrites app.mrb the
    # Propshaft cache is never invalidated and asset_path('app.mrb') keeps
    # returning the stale fingerprinted URL until the Rails process is restarted.
    #
    # We side-step that by invoking the cache sweeper directly after every
    # successful recompile. This is a no-op if Propshaft is not in use.
    def invalidate_asset_pipeline_cache
      return unless Rails.application.respond_to?(:assets)

      assets = Rails.application.assets
      return unless assets.respond_to?(:load_path)

      load_path = assets.load_path
      return unless load_path.respond_to?(:cache_sweeper)

      load_path.cache_sweeper.execute
    end

    # What a compile depends on: the list of the source files and the
    # newest mtime among them. The list is there for a deleted file,
    # which leaves the newest mtime as it was.
    def source_signature
      source_files = Dir.glob(File.join(@source_dir, "**", "*.rb"))
      plugin_files = plugin_source_files
      all_files = (source_files + plugin_files).map(&:to_s).sort
      return [all_files, Time.at(0)] if all_files.empty?

      [all_files, all_files.map { |f| File.mtime(f) }.max]
    end

    def build_plugins
      registry = Plugin::Registry.new(Rails.root)
      return registry if registry.specs.empty?

      registry.validate!
      registry.sync_assets
      registry
    rescue Plugin::Error => e
      Rails.logger.error "Funicular plugin compilation failed: #{e.message}"
      Plugin::Registry.new(Rails.root)
    end

    def plugin_source_files
      registry = Plugin::Registry.new(Rails.root)
      registry.local_source_files + registry.specs.flat_map { |spec| spec.css_paths.map(&:to_s) }
    rescue Plugin::Error
      []
    end
  end
end
